// Copyright 2024 LiveKit, Inc.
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

import 'dart:math' show min;
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../logger.dart';

const defaultRatchetSalt = 'LKFrameEncryptionKey';
const defaultMagicBytes = 'LK-ROCKS';
const defaultRatchetWindowSize = 16;
const defaultFailureTolerance = -1;
const defaultKeyRingSize = 16;
const _maxKeyRingSize = 256;
const defaultDiscardFrameWhenCryptorNotReady = false;

class KeyInfo {
  final String participantId;
  final int keyIndex;
  final Uint8List key;
  KeyInfo({
    required this.participantId,
    required this.keyIndex,
    required this.key,
  });
}

abstract class KeyProvider {
  Future<void> setSharedKey(String key, {int? keyIndex});
  Future<Uint8List> ratchetSharedKey({int? keyIndex});
  Future<Uint8List> exportSharedKey({int? keyIndex});
  Future<void> setKey(String key, {String? participantId, int? keyIndex});
  Future<void> setRawKey(Uint8List key, {String? participantId, int? keyIndex});
  Future<Uint8List> ratchetKey(String participantId, int? keyIndex);
  Future<Uint8List> exportKey(String participantId, int? keyIndex);
  Future<void> setSifTrailer(Uint8List trailer);
  rtc.KeyProvider get keyProvider;
}

class BaseKeyProvider implements KeyProvider {
  final Map<String, int> _latestSetIndex = {};
  int _latestSharedIndex = 0;
  final Map<String, Map<int, Uint8List>> _keys = {};
  // Held weakly: a room's E2EEManager registers here, and the key provider
  // can outlive the room when an app reuses it across rooms.
  final List<WeakReference<Future<void> Function(String? participantId)>> _keyIndexListeners = [];
  // Index changes apply in the order they were asked for, not the order
  // their key ring writes finish, so an older call that finishes late does
  // not undo a newer one. Keyed by participant, null for the shared key.
  int _keyIndexSequence = 0;
  final Map<String?, int> _appliedKeyIndexSequence = {};

  int getLatestIndex(String participantId) {
    if (options.sharedKey) {
      return _latestSharedIndex;
    }
    return _latestSetIndex[participantId] ?? 0;
  }

  Uint8List? _sharedKey;
  final rtc.KeyProviderOptions options;
  final rtc.KeyProvider _keyProvider;
  @override
  rtc.KeyProvider get keyProvider => _keyProvider;

  Uint8List? get sharedKey => _sharedKey;

  /// Registers [listener] to run after the index a participant encrypts
  /// with is set. It gets the participant, or null when the shared key index
  /// changed, which applies to every participant. A listener registered
  /// twice runs once.
  ///
  /// The key provider only holds [listener] weakly, so the caller must keep a
  /// reference to it for as long as it should run.
  @internal
  void addKeyIndexListener(Future<void> Function(String? participantId) listener) {
    _keyIndexListeners.removeWhere((ref) => ref.target == null);
    if (!_keyIndexListeners.any((ref) => ref.target == listener)) {
      _keyIndexListeners.add(WeakReference(listener));
    }
  }

  @internal
  void removeKeyIndexListener(Future<void> Function(String? participantId) listener) {
    _keyIndexListeners.removeWhere((ref) => ref.target == null || ref.target == listener);
  }

  Future<void> _recordKeyIndex(String? participantId, int slot, int sequence) async {
    if (sequence < (_appliedKeyIndexSequence[participantId] ?? 0)) {
      return;
    }
    _appliedKeyIndexSequence[participantId] = sequence;
    if (participantId == null) {
      _latestSharedIndex = slot;
    } else {
      _latestSetIndex[participantId] = slot;
    }
    for (final ref in _keyIndexListeners.toList()) {
      await ref.target?.call(participantId);
    }
  }

  BaseKeyProvider(this._keyProvider, this.options);

  static Future<BaseKeyProvider> create({
    bool sharedKey = true,
    String? ratchetSalt,
    String? uncryptedMagicBytes,
    int? ratchetWindowSize,
    int? failureTolerance,
    int? keyRingSize,
    bool? discardFrameWhenCryptorNotReady,
  }) async {
    final rtc.KeyProviderOptions options = rtc.KeyProviderOptions(
      sharedKey: sharedKey,
      ratchetSalt: Uint8List.fromList((ratchetSalt ?? defaultRatchetSalt).codeUnits),
      ratchetWindowSize: ratchetWindowSize ?? defaultRatchetWindowSize,
      uncryptedMagicBytes: Uint8List.fromList((uncryptedMagicBytes ?? defaultMagicBytes).codeUnits),
      failureTolerance: failureTolerance ?? defaultFailureTolerance,
      keyRingSize: keyRingSize ?? defaultKeyRingSize,
      discardFrameWhenCryptorNotReady: discardFrameWhenCryptorNotReady ?? defaultDiscardFrameWhenCryptorNotReady,
    );
    final keyProvider = await rtc.frameCryptorFactory.createDefaultKeyProvider(options);
    return BaseKeyProvider(keyProvider, options);
  }

  @override
  Future<void> setSharedKey(String key, {int? keyIndex}) async {
    _sharedKey = Uint8List.fromList(key.codeUnits);
    final index = keyIndex ?? 0;
    final sequence = ++_keyIndexSequence;
    await _keyProvider.setSharedKey(key: _sharedKey!, index: index);
    // Recorded once the key ring holds the key, so nothing encrypts at the
    // new index before its key is there.
    final slot = _ringIndex(index);
    if (slot != null) {
      await _recordKeyIndex(null, slot, sequence);
    }
  }

  /// The key ring slot a key set at [keyIndex] lands in, or null when the
  /// index does not move the current slot.
  ///
  /// The native key ring clamps its size to 1...256 and stores a key at
  /// [keyIndex] modulo that size. A negative index replaces the key in the
  /// current slot instead.
  int? _ringIndex(int keyIndex) {
    if (keyIndex < 0) {
      return null;
    }
    final size = options.keyRingSize;
    final ringSize = size <= 0 ? defaultKeyRingSize : min(size, _maxKeyRingSize);
    return keyIndex % ringSize;
  }

  /// Moves the index [participantId] encrypts with, or the shared key index
  /// in shared key mode, to the key ring slot [keyIndex] lands in, without
  /// setting a key. A negative index changes nothing, and so does a null
  /// [participantId] in per-participant mode.
  @internal
  Future<void> setCurrentKeyIndex(int keyIndex, {String? participantId}) async {
    final slot = _ringIndex(keyIndex);
    if (slot == null) {
      return;
    }
    if (options.sharedKey) {
      await _recordKeyIndex(null, slot, ++_keyIndexSequence);
    } else if (participantId != null) {
      await _recordKeyIndex(participantId, slot, ++_keyIndexSequence);
    }
  }

  @override
  Future<Uint8List> ratchetSharedKey({int? keyIndex}) async {
    if (_sharedKey == null) {
      throw Exception('shared key not set');
    }
    _sharedKey = await _keyProvider.ratchetSharedKey(index: keyIndex ?? 0);
    return _sharedKey!;
  }

  @override
  Future<Uint8List> exportSharedKey({int? keyIndex}) async {
    if (_sharedKey == null) {
      throw Exception('shared key not set');
    }
    return _keyProvider.exportSharedKey(index: keyIndex ?? 0);
  }

  @override
  Future<Uint8List> ratchetKey(String participantId, int? keyIndex) =>
      _keyProvider.ratchetKey(participantId: participantId, index: keyIndex ?? 0);

  @override
  Future<Uint8List> exportKey(String participantId, int? keyIndex) =>
      _keyProvider.exportKey(participantId: participantId, index: keyIndex ?? 0);

  @override
  Future<void> setKey(String key, {String? participantId, int? keyIndex}) async {
    if (options.sharedKey) {
      return setSharedKey(key, keyIndex: keyIndex);
    }
    final keyInfo = KeyInfo(
      participantId: participantId ?? '',
      keyIndex: keyIndex ?? 0,
      key: Uint8List.fromList(key.codeUnits),
    );
    return _setKey(keyInfo);
  }

  @override
  Future<void> setRawKey(Uint8List key, {String? participantId, int? keyIndex}) async {
    return setKey(String.fromCharCodes(key), participantId: participantId, keyIndex: keyIndex);
  }

  Future<void> _setKey(KeyInfo keyInfo) async {
    if (!_keys.containsKey(keyInfo.participantId)) {
      _keys[keyInfo.participantId] = {};
    }
    logger.info('_setKey for ${keyInfo.participantId}, idx: ${keyInfo.keyIndex}');
    _keys[keyInfo.participantId]![keyInfo.keyIndex] = keyInfo.key;
    final sequence = ++_keyIndexSequence;
    final installed = await _keyProvider.setKey(
      participantId: keyInfo.participantId,
      index: keyInfo.keyIndex,
      key: keyInfo.key,
    );
    if (!installed) {
      logger.warning('the key ring did not take the key for ${keyInfo.participantId} at index ${keyInfo.keyIndex}');
      return;
    }
    final slot = _ringIndex(keyInfo.keyIndex);
    if (slot != null) {
      await _recordKeyIndex(keyInfo.participantId, slot, sequence);
    }
  }

  @override
  Future<void> setSifTrailer(Uint8List trailer) async {
    return _keyProvider.setSifTrailer(trailer: trailer);
  }
}
