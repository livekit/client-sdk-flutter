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

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import '../mock/e2ee_fake_manager.dart';

BaseKeyProvider _keyProvider({required bool sharedKey, int keyRingSize = 16}) => BaseKeyProvider(
  TestKeyProvider(),
  rtc.KeyProviderOptions(
    sharedKey: sharedKey,
    ratchetSalt: Uint8List(16),
    ratchetWindowSize: 16,
    keyRingSize: keyRingSize,
    failureTolerance: -1,
    discardFrameWhenCryptorNotReady: false,
  ),
);

void main() {
  group('shared key mode', () {
    test('defaults to index 0 before any key is set', () {
      final keyProvider = _keyProvider(sharedKey: true);
      expect(keyProvider.getLatestIndex('alice'), 0);
    });

    test('setSharedKey moves the index used for every participant', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      await keyProvider.setSharedKey('key', keyIndex: 5);
      expect(keyProvider.getLatestIndex('alice'), 5);
      expect(keyProvider.getLatestIndex('bob'), 5);
    });

    test('setKey and setRawKey move the shared index', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      await keyProvider.setKey('key', keyIndex: 3);
      expect(keyProvider.getLatestIndex('alice'), 3);
      await keyProvider.setRawKey(Uint8List.fromList('key'.codeUnits), keyIndex: 7);
      expect(keyProvider.getLatestIndex('alice'), 7);
    });

    test('setSharedKey without an index goes back to index 0', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      await keyProvider.setSharedKey('key', keyIndex: 5);
      await keyProvider.setSharedKey('key');
      expect(keyProvider.getLatestIndex('alice'), 0);
    });

    test('wraps the index to the key ring slot the key lands in', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      await keyProvider.setSharedKey('key', keyIndex: 16);
      expect(keyProvider.getLatestIndex('alice'), 0);
      await keyProvider.setSharedKey('key', keyIndex: 19);
      expect(keyProvider.getLatestIndex('alice'), 3);
    });

    test('wraps with the ring size clamped to 256', () async {
      final keyProvider = _keyProvider(sharedKey: true, keyRingSize: 300);
      await keyProvider.setSharedKey('key', keyIndex: 260);
      expect(keyProvider.getLatestIndex('alice'), 4);
    });

    test('a negative index keeps the current index', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      await keyProvider.setSharedKey('key', keyIndex: 5);
      await keyProvider.setSharedKey('key', keyIndex: -1);
      expect(keyProvider.getLatestIndex('alice'), 5);
    });
  });

  group('key index listeners', () {
    test('run with null after the shared key index changes', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      final calls = <(String?, int)>[];
      _listen(keyProvider, (participantId) async {
        calls.add((participantId, keyProvider.getLatestIndex('alice')));
      });
      await keyProvider.setSharedKey('key', keyIndex: 5);
      expect(calls, [(null, 5)]);
    });

    test('run with the participant after its key index changes', () async {
      final keyProvider = _keyProvider(sharedKey: false);
      final calls = <(String?, int)>[];
      _listen(keyProvider, (participantId) async {
        calls.add((participantId, keyProvider.getLatestIndex(participantId!)));
      });
      await keyProvider.setKey('key', participantId: 'alice', keyIndex: 18);
      expect(calls, [('alice', 2)]);
    });

    test('run only after the key ring holds the key', () async {
      final ring = TestKeyProvider();
      final keyProvider = BaseKeyProvider(
        ring,
        rtc.KeyProviderOptions(
          sharedKey: true,
          ratchetSalt: Uint8List(16),
          ratchetWindowSize: 16,
          keyRingSize: 16,
          failureTolerance: -1,
          discardFrameWhenCryptorNotReady: false,
        ),
      );
      Uint8List? keyWhenNotified;
      _listen(keyProvider, (_) async {
        keyWhenNotified = await ring.exportSharedKey(index: 5);
      });
      await keyProvider.setSharedKey('key', keyIndex: 5);
      expect(keyWhenNotified, Uint8List.fromList('key'.codeUnits));
    });

    test('do not run for a negative index', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      var calls = 0;
      _listen(keyProvider, (_) async => calls++);
      await keyProvider.setSharedKey('key', keyIndex: -1);
      expect(calls, 0);
    });

    test('run once when added twice and stop after removal', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      var calls = 0;
      Future<void> listener(String? _) async => calls++;
      keyProvider.addKeyIndexListener(listener);
      keyProvider.addKeyIndexListener(listener);
      await keyProvider.setSharedKey('key', keyIndex: 1);
      expect(calls, 1);
      keyProvider.removeKeyIndexListener(listener);
      await keyProvider.setSharedKey('key', keyIndex: 2);
      expect(calls, 1);
    });
  });

  group('overlapping index changes', () {
    test('an older setSharedKey that finishes last does not undo a newer one', () async {
      final ring = _SlowKeyProvider();
      final keyProvider = BaseKeyProvider(ring, _options(sharedKey: true));
      final older = keyProvider.setSharedKey('k1', keyIndex: 1);
      final newer = keyProvider.setSharedKey('k2', keyIndex: 2);
      ring.finish(1); // the newer write lands first
      await newer;
      ring.finish(0);
      await older;
      expect(keyProvider.getLatestIndex('alice'), 2);
    });

    test('a setSharedKey still in flight does not undo a later setCurrentKeyIndex', () async {
      final ring = _SlowKeyProvider();
      final keyProvider = BaseKeyProvider(ring, _options(sharedKey: true));
      final pending = keyProvider.setSharedKey('k1', keyIndex: 1);
      await keyProvider.setCurrentKeyIndex(2, participantId: 'alice');
      ring.finish(0);
      await pending;
      expect(keyProvider.getLatestIndex('alice'), 2);
    });

    test('a key the key ring did not take does not move the index', () async {
      final keyProvider = BaseKeyProvider(_RejectingKeyProvider(), _options(sharedKey: false));
      var calls = 0;
      _listen(keyProvider, (_) async => calls++);
      await keyProvider.setKey('key', participantId: 'alice', keyIndex: 3);
      expect(keyProvider.getLatestIndex('alice'), 0);
      expect(calls, 0);
    });
  });

  group('setCurrentKeyIndex', () {
    test('moves the shared index for every participant and notifies', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      final calls = <String?>[];
      _listen(keyProvider, (participantId) async => calls.add(participantId));
      await keyProvider.setCurrentKeyIndex(4, participantId: 'alice');
      expect(keyProvider.getLatestIndex('alice'), 4);
      expect(keyProvider.getLatestIndex('bob'), 4);
      expect(calls, [null]);
    });

    test('moves only that participant in per-participant mode', () async {
      final keyProvider = _keyProvider(sharedKey: false);
      final calls = <String?>[];
      _listen(keyProvider, (participantId) async => calls.add(participantId));
      await keyProvider.setCurrentKeyIndex(4, participantId: 'alice');
      expect(keyProvider.getLatestIndex('alice'), 4);
      expect(keyProvider.getLatestIndex('bob'), 0);
      expect(calls, ['alice']);
    });

    test('records the shared index without a participant', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      await keyProvider.setCurrentKeyIndex(6);
      expect(keyProvider.getLatestIndex('alice'), 6);
    });

    test('does nothing without a participant in per-participant mode', () async {
      final keyProvider = _keyProvider(sharedKey: false);
      var calls = 0;
      _listen(keyProvider, (_) async => calls++);
      await keyProvider.setCurrentKeyIndex(6);
      expect(calls, 0);
    });

    test('wraps to the key ring and ignores a negative index', () async {
      final keyProvider = _keyProvider(sharedKey: true);
      await keyProvider.setCurrentKeyIndex(17, participantId: 'alice');
      expect(keyProvider.getLatestIndex('alice'), 1);
      var calls = 0;
      _listen(keyProvider, (_) async => calls++);
      await keyProvider.setCurrentKeyIndex(-1, participantId: 'alice');
      expect(keyProvider.getLatestIndex('alice'), 1);
      expect(calls, 0);
    });
  });

  group('per-participant key mode', () {
    test('tracks the index per participant', () async {
      final keyProvider = _keyProvider(sharedKey: false);
      await keyProvider.setKey('key', participantId: 'alice', keyIndex: 2);
      expect(keyProvider.getLatestIndex('alice'), 2);
      expect(keyProvider.getLatestIndex('bob'), 0);
    });

    test('wraps the index to the key ring slot', () async {
      final keyProvider = _keyProvider(sharedKey: false);
      await keyProvider.setKey('key', participantId: 'alice', keyIndex: 18);
      expect(keyProvider.getLatestIndex('alice'), 2);
    });
  });
}

rtc.KeyProviderOptions _options({required bool sharedKey}) => rtc.KeyProviderOptions(
  sharedKey: sharedKey,
  ratchetSalt: Uint8List(16),
  ratchetWindowSize: 16,
  keyRingSize: 16,
  failureTolerance: -1,
  discardFrameWhenCryptorNotReady: false,
);

/// A key ring whose shared key writes finish only when the test says so.
class _SlowKeyProvider extends TestKeyProvider {
  final List<Completer<void>> _writes = [];

  void finish(int write) => _writes[write].complete();

  @override
  Future<void> setSharedKey({required Uint8List key, int index = 0}) {
    final write = Completer<void>();
    _writes.add(write);
    return write.future;
  }
}

/// A key ring that refuses every per-participant key.
class _RejectingKeyProvider extends TestKeyProvider {
  @override
  Future<bool> setKey({required String participantId, required int index, required Uint8List key}) async => false;
}

// The key provider holds listeners weakly, so the tests keep them alive.
final _heldListeners = <Object>[];

void _listen(BaseKeyProvider keyProvider, Future<void> Function(String? participantId) listener) {
  _heldListeners.add(listener);
  keyProvider.addKeyIndexListener(listener);
}
