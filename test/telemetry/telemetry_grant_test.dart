// Copyright 2026 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

/// A Cloud project whose token carries no observability grant gets nothing; one whose token does
/// gets its uploads. Every connection is intercepted: nothing leaves the machine. Its own process:
/// the core reads `LK_TELEMETRY_ENDPOINT`, which skips the Cloud rules, once at install.
@TestOn('vm && !windows')
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/ffi/ffi_io.dart' as ffi;

void main() {
  test('a grantless token uploads nothing, a granted one uploads', () async {
    _unsetEnv('LK_TELEMETRY_ENDPOINT'); // CI sets it for the e2e story; the core reads it at install
    final intercept = _Intercept();
    HttpOverrides.global = intercept; // before the pipeline creates its client
    if (Room().telemetry == null) {
      markTestSkipped('no native library');
      return;
    }

    final denied = ffi.telemetryScope()!
      ..setServer(url: 'wss://grant-denied.livekit.cloud', token: _token(grant: false));
    for (var i = 0; i < 5; i++) {
      denied.emitCustom(name: 'grant.denied', attributes: {'i': '$i'});
    }
    _appState(ffi.AppState.background); // uploads the whole cache
    await Future<void>.delayed(const Duration(seconds: 7)); // past the idle 5 s poll
    expect(intercept.hosts, isEmpty, reason: ffi.telemetryDiagnostics());
    expect(ffi.telemetryStats()!.uploadsSent + ffi.telemetryStats()!.uploadFailures, 0);

    // The positive control, same process and method: a granted project's records are sent.
    final granted = ffi.telemetryScope()!
      ..setServer(url: 'wss://grant-allowed.livekit.cloud', token: _token(grant: true));
    for (var i = 0; i < 5; i++) {
      granted.emitCustom(name: 'grant.allowed', attributes: {'i': '$i'});
    }
    _appState(ffi.AppState.foreground);
    _appState(ffi.AppState.background);
    for (var i = 0; i < 100 && intercept.hosts.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(intercept.hosts, isNotEmpty, reason: ffi.telemetryDiagnostics());
    expect(intercept.hosts.toSet(), {'grant-allowed.livekit.cloud'}, reason: 'never the grantless project');
  });
}

/// Records every host the transport connects to and fails the connection.
class _Intercept extends HttpOverrides {
  final hosts = <String>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, _, _) {
          hosts.add(uri.host);
          return Future.error(const SocketException('intercepted'));
        };
}

void _appState(ffi.AppState state) => ffi.telemetrySetDeviceState(
  state: ffi.DeviceState(
    thermal: ffi.ThermalState.unknown,
    appState: state,
    memory: ffi.MemoryPressure.normal,
    network: ffi.NetworkType.wifi,
  ),
);

/// Claims only: the core reads them, the server would verify the signature.
String _token({required bool grant}) {
  String part(Object json) => base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  final exp = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000;
  return '${part({'alg': 'HS256', 'typ': 'JWT'})}.${part({
    'exp': exp,
    'video': {'roomJoin': true},
    if (grant) 'observability': {'write': true},
  })}.signature';
}

/// Removes a variable from the process environment, where the core reads it (libc `unsetenv`).
void _unsetEnv(String name) {
  final libc = DynamicLibrary.process();
  final malloc = libc.lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');
  final unsetenv = libc.lookupFunction<Int32 Function(Pointer<Uint8>), int Function(Pointer<Uint8>)>('unsetenv');
  final bytes = utf8.encode(name);
  final cName = malloc(bytes.length + 1); // ponytail: never freed, one short string per test process
  cName.asTypedList(bytes.length + 1)
    ..setAll(0, bytes)
    ..[bytes.length] = 0;
  unsetenv(cName);
}
