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

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Checks the web backend's bindings against the livekit-client build bundled
/// in assets/js, by reading both as text. It runs on the VM, so a bump of the
/// bundle that renames something the bindings use, or passes fewer arguments
/// to an event than a listener declares, fails here instead of in a browser.
///
/// What it cannot see: whether a member does what the bindings assume, and
/// members livekit-client creates at runtime under other names.
void main() {
  final bundle = File('assets/js/livekit-client.esm.js').readAsStringSync();
  String binding(String name) => File('lib/src/core/backend/js/bindings/$name.dart').readAsStringSync();

  test('the bundle is the version the bindings name', () {
    final bundled = RegExp(r'var version\$1 = "([\d.]+)"').firstMatch(bundle)?.group(1);
    final named = RegExp(r"kBundledLiveKitJsVersion = '([\d.]+)'").firstMatch(binding('module'))?.group(1);
    expect(bundled, isNotNull);
    expect(named, bundled);
  });

  test('the module exports what JsLiveKitModule reads', () {
    final exports = _exports(bundle);
    final module = binding('module');
    final names = {
      ..._externalNames(module),
      for (final match in RegExp(r"@JS\('(\w+)'\)").allMatches(module)) match.group(1)!,
    }..removeWhere((name) => name.endsWith('Class'));
    expect(
      names,
      containsAll(['Room', 'ConnectionError', 'BaseKeyProvider', 'RpcError', 'isE2EESupported', 'setWrapperSdkInfo']),
    );
    expect(exports, containsAll(names));
  });

  test('every room event a listener subscribes to exists and passes enough arguments', () {
    final eventKeys = {
      for (final match in RegExp(r'RoomEvent\["(\w+)"\] = "(\w+)"').allMatches(bundle))
        match.group(2)!: match.group(1)!,
    };
    final declared = _declaredListenerArity(binding('room'));
    expect(declared.keys, containsAll(['participantConnected', 'trackSubscribed', 'dataReceived', 'trackMuted']));
    // Emits with fewer arguments that cannot reach the listener.
    const fewerArgumentsUnreachable = {
      // Emitted with the error alone only for a room without encryption, the
      // backend subscribes only for a room with it.
      'encryptionError': 1,
    };

    for (final MapEntry(key: event, value: arity) in declared.entries) {
      final key = eventKeys[event];
      expect(key, isNotNull, reason: 'RoomEvent has no "$event"');
      final emitted = _emitArgumentCounts(bundle, key!)..remove(fewerArgumentsUnreachable[event]);
      expect(emitted, isNotEmpty, reason: 'nothing emits RoomEvent.$key');
      // dart2js throws when a JS caller passes fewer arguments than the Dart
      // listener declares.
      expect(emitted.reduce((a, b) => a < b ? a : b), greaterThanOrEqualTo(arity), reason: 'RoomEvent.$key');
    }
  });

  test('the members the bindings use are defined in the bundle', () {
    final room = binding('room');
    // JsServerInfo is a protobuf message, its fields are checked below.
    final serverInfo = _externalNames(RegExp(r'extension type JsServerInfo[^}]*\}').firstMatch(room)!.group(0)!);
    final members =
        {
            for (final file in ['participant', 'track', 'proto', 'errors', 'e2ee', 'rpc', 'data_stream'])
              ..._externalNames(binding(file)),
            ..._externalNames(room),
          }
          ..removeAll(serverInfo)
          // Object literal factories, not members.
          ..removeWhere((name) => name.startsWith('Js'));
    expect(
      members,
      containsAll([
        'participantInfo',
        'roomInfo',
        'publishTrack',
        'setVideoDimensions',
        'performRpc',
        'responseTimeout',
      ]),
    );
    // The worker creates the ratchet results the key provider reports.
    final worker = File('assets/js/livekit-client.e2ee.worker.js').readAsStringSync();
    final missing = [
      for (final member in members)
        if (!_defined(bundle, member) && !_defined(worker, member)) member,
    ];
    expect(missing, isEmpty);

    final fields = RegExp(
      r'makeMessageType\("livekit\.ServerInfo", \(\) => \[([\s\S]*?)\]\);',
    ).firstMatch(bundle)?.group(1);
    expect(fields, isNotNull);
    for (final field in serverInfo) {
      expect(fields, contains('name: "${_snakeCase(field)}"'), reason: 'ServerInfo has no $field');
    }
  });

  test('the E2EE worker is bundled', () {
    final worker = File('assets/js/livekit-client.e2ee.worker.js');
    expect(worker.existsSync(), isTrue);
    // The messages the room's E2EE manager posts.
    expect(worker.readAsStringSync(), allOf(contains("case 'setKey'"), contains("case 'ratchetRequest'")));
  });

  test('JsConnectionErrorReason has the values of ConnectionErrorReason', () {
    final values = {
      for (final match in RegExp(r'ConnectionErrorReason\["(\w+)"\] = (\d+)').allMatches(bundle))
        match.group(1)!: int.parse(match.group(2)!),
    };
    final body = RegExp(r'enum JsConnectionErrorReason \{([^}]*)\}').firstMatch(binding('errors'))!.group(1)!;
    final declared = body.split(',').map((v) => v.trim()).where((v) => v.isNotEmpty).toList();
    expect(values, hasLength(declared.length));
    for (final (index, name) in declared.indexed) {
      final jsName = name[0].toUpperCase() + name.substring(1);
      expect(values[jsName], index, reason: 'ConnectionErrorReason.$jsName');
    }
  });
}

/// The names in the module's export list, aliases resolved.
Set<String> _exports(String bundle) {
  final start = bundle.lastIndexOf(RegExp(r'export\s*\{'));
  final list = bundle.substring(bundle.indexOf('{', start) + 1, bundle.indexOf('}', start));
  return {for (final entry in list.split(',')) entry.trim().split(RegExp(r'\s+as\s+')).last};
}

/// The JS names of the external members declared in a bindings file: a
/// method or getter name, or its @JS rename.
Set<String> _externalNames(String source) {
  final names = <String>{};
  final declaration = RegExp(r"(?:@JS\('(\w+)'\)\s*)?external\s+(?:factory\s+)?[^;]*?\b(?:get\s+(\w+)\s*;|(\w+)\s*\()");
  for (final match in declaration.allMatches(source)) {
    final name = match.group(1) ?? match.group(2) ?? match.group(3);
    if (name != null) names.add(name);
  }
  return names;
}

/// Event name to the argument count its listener declares, read from
/// JsRoomEvents. Events subscribed through JsParticipantInfoEvent take the
/// enum's values.
Map<String, int> _declaredListenerArity(String source) {
  int count(String parameters) => parameters.split(',').where((p) => p.trim().isNotEmpty).length;
  final result = <String, int>{
    for (final match in RegExp(r"on\(\s*'(\w+)',\s*\(\(([^)]*)\)").allMatches(source))
      match.group(1)!: count(match.group(2)!),
  };
  final byEnum = RegExp(r'on\(\s*event\.name,\s*\(\(([^)]*)\)').firstMatch(source);
  final enumBody = RegExp(r'enum JsParticipantInfoEvent \{([^}]*)\}').firstMatch(source);
  if (byEnum != null && enumBody != null) {
    for (final value in enumBody.group(1)!.split(',').map((v) => v.trim()).where((v) => v.isNotEmpty)) {
      result[value] = count(byEnum.group(1)!);
    }
  }
  return result;
}

/// The argument counts, event included, of every emit of RoomEvent.[key].
List<int> _emitArgumentCounts(String bundle, String key) {
  final counts = <int>[];
  for (final match in RegExp('(?:emit|emitWhenConnected)\\(RoomEvent\\.$key\\b').allMatches(bundle)) {
    var depth = 1;
    var arguments = 1;
    for (var i = match.end; i < bundle.length && depth > 0; i++) {
      switch (bundle[i]) {
        case '(' || '[' || '{':
          depth++;
        case ')' || ']' || '}':
          depth--;
        case ',' when depth == 1:
          arguments++;
      }
    }
    // The event itself is not passed to listeners.
    counts.add(arguments - 1);
  }
  return counts;
}

String _snakeCase(String name) => name.replaceAllMapped(RegExp('[A-Z]'), (m) => '_${m[0]!.toLowerCase()}');

/// Whether the bundle defines [member] as a method, a getter or a field.
bool _defined(String bundle, String member) =>
    RegExp('[\\s;{}]$member\\([^()]*(?:\\([^()]*\\)[^()]*)*\\)\\s*\\{').hasMatch(bundle) ||
    bundle.contains('get $member()') ||
    bundle.contains('this.$member = ') ||
    // a key of an object literal, plain or shorthand
    RegExp('[{,]\\s*$member\\s*[,:}]').hasMatch(bundle);
