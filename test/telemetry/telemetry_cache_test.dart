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

@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/telemetry/telemetry_io.dart' as telemetry;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('desktop opt-out purges only the current executable installation', () async {
    final root = await Directory.systemTemp.createTemp('livekit-cache-ownership-');
    addTearDown(() => root.delete(recursive: true));
    final base = p.join(root.path, 'cache');
    Future<String> install(String app) async {
      final file = await File(p.join(root.path, app, 'client')).create(recursive: true);
      return file.resolveSymbolicLinks();
    }

    final first = await install('one');
    final second = await install('two');
    final firstCache = telemetry.desktopStorageDirectory(base, first);
    final secondCache = telemetry.desktopStorageDirectory(base, second);
    final legacy = p.join(base, 'livekit-telemetry-client');
    Future<File> mark(String directory, String value) async {
      final marker = File(p.join(directory, value));
      await marker.create(recursive: true);
      return marker.writeAsString(value);
    }

    await mark(firstCache, 'first');
    final other = await mark(secondCache, 'second');
    final ambiguous = await mark(legacy, 'legacy');
    telemetry.storageDirectory = telemetry.desktopStorageDirectory(base, first);
    expect(telemetry.storageDirectory, firstCache);
    await LiveKitClient.disableTelemetry();
    expect(await Directory(firstCache).exists(), isFalse);
    expect(await other.exists(), isTrue);
    expect(await other.readAsString(), 'second');
    expect(await ambiguous.readAsString(), 'legacy');
  });
}
