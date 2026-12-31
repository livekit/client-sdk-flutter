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
  final List<WeakReference<Future<void> Function(String? participantId)>> _keyIndexListeners = [];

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

  /// Registers [listener] to run after the index a participant encrypts with
  /// is set, with that participant or null for the shared key.
  ///
  /// Held weakly, since the key provider can outlive the room whose
  /// E2EEManager registered it. The caller must keep a reference.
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

  Future<void> _notifyKeyIndexChanged(String? participantId) async {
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
    _latestSharedIndex = _ringIndex(index) ?? _latestSharedIndex;
    await _keyProvider.setSharedKey(key: _sharedKey!, index: index);
    // Live senders move only once the key ring holds the key.
    if (index >= 0) {
      await _notifyKeyIndexChanged(null);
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
  /// in shared key mode, without setting a key. A negative index, or a null
  /// [participantId] in per-participant mode, changes nothing.
  @internal
  Future<void> setCurrentKeyIndex(int keyIndex, {String? participantId}) async {
    final slot = _ringIndex(keyIndex);
    if (slot == null) {
      return;
    }
    if (options.sharedKey) {
      _latestSharedIndex = slot;
      await _notifyKeyIndexChanged(null);
    } else if (participantId != null) {
      _latestSetIndex[participantId] = slot;
      await _notifyKeyIndexChanged(participantId);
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
    final index = _ringIndex(keyInfo.keyIndex);
    if (index != null) {
      _latestSetIndex[keyInfo.participantId] = index;
    }
    await _keyProvider.setKey(
      participantId: keyInfo.participantId,
      index: keyInfo.keyIndex,
      key: keyInfo.key,
    );
    if (index != null) {
      await _notifyKeyIndexChanged(keyInfo.participantId);
    }
  }

  @override
  Future<void> setSifTrailer(Uint8List trailer) async {
    return _keyProvider.setSifTrailer(trailer: trailer);
  }
}
