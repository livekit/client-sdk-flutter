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

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/e2ee/key_provider.dart' show KeyProviderBackend;

class _FakeBackend implements KeyProviderBackend {
  final List<String> calls = [];

  @override
  Future<void> setKey(Uint8List key, {String? participantId, required int keyIndex}) async =>
      calls.add('setKey ${String.fromCharCodes(key)} ${participantId ?? 'shared'} $keyIndex');

  @override
  Future<Uint8List> ratchetKey({String? participantId, required int keyIndex}) async {
    calls.add('ratchetKey ${participantId ?? 'shared'} $keyIndex');
    return Uint8List.fromList('ratcheted'.codeUnits);
  }
}

rtc.KeyProviderOptions _options({required bool sharedKey}) => rtc.KeyProviderOptions(
  sharedKey: sharedKey,
  ratchetSalt: Uint8List.fromList(defaultRatchetSalt.codeUnits),
  ratchetWindowSize: defaultRatchetWindowSize,
  failureTolerance: defaultFailureTolerance,
  keyRingSize: defaultKeyRingSize,
);

void main() {
  group('a key provider without a native key provider', () {
    test('hands a shared key set before the room connected to the backend', () async {
      final provider = BaseKeyProvider.forBackend(_options(sharedKey: true));
      await provider.setSharedKey('first');
      await provider.setSharedKey('second', keyIndex: 2);

      final backend = _FakeBackend();
      await provider.attachBackend(backend);
      expect(backend.calls, ['setKey second shared 2']);

      await provider.setKey('third', keyIndex: 3);
      expect(backend.calls.last, 'setKey third shared 3');
    });

    test('hands per participant keys over with the current index last', () async {
      final provider = BaseKeyProvider.forBackend(_options(sharedKey: false));
      await provider.setKey('a1', participantId: 'alice', keyIndex: 1);
      await provider.setKey('a0', participantId: 'alice', keyIndex: 0);
      await provider.setKey('a2', participantId: 'alice', keyIndex: 2);
      await provider.setKey('a1b', participantId: 'alice', keyIndex: 1);

      final backend = _FakeBackend();
      await provider.attachBackend(backend);
      expect(backend.calls, ['setKey a0 alice 0', 'setKey a2 alice 2', 'setKey a1b alice 1']);
    });

    test('ratchets through the backend and exports the ratcheted key', () async {
      final provider = BaseKeyProvider.forBackend(_options(sharedKey: false));
      await provider.setKey('key', participantId: 'alice');
      final backend = _FakeBackend();
      await provider.attachBackend(backend);

      final ratcheted = await provider.ratchetKey('alice', 0);
      expect(String.fromCharCodes(ratcheted), 'ratcheted');
      expect(backend.calls.last, 'ratchetKey alice 0');
      expect(String.fromCharCodes(await provider.exportKey('alice', 0)), 'ratcheted');
    });

    test('ratchets the shared key through the backend', () async {
      final provider = BaseKeyProvider.forBackend(_options(sharedKey: true));
      await provider.setSharedKey('key');
      await provider.attachBackend(_FakeBackend());

      await provider.ratchetSharedKey();
      expect(String.fromCharCodes(await provider.exportSharedKey()), 'ratcheted');
    });

    test('cannot ratchet without a connected room', () async {
      final provider = BaseKeyProvider.forBackend(_options(sharedKey: true));
      await provider.setSharedKey('key');
      await expectLater(provider.ratchetSharedKey(), throwsStateError);
    });

    test('stops handing keys to a detached backend', () async {
      final provider = BaseKeyProvider.forBackend(_options(sharedKey: true));
      final backend = _FakeBackend();
      await provider.attachBackend(backend);
      provider.detachBackend(backend);
      await provider.setSharedKey('later');
      expect(backend.calls, isEmpty);
      expect(String.fromCharCodes(provider.sharedKey!), 'later');
    });

    test('has no native key provider', () {
      final provider = BaseKeyProvider.forBackend(_options(sharedKey: true));
      expect(() => provider.keyProvider, throwsUnsupportedError);
    });
  });
}
