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

import 'package:flutter/foundation.dart' show kIsWeb;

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

/// Where a [BaseKeyProvider] without a native key provider sends its keys.
/// On web that is the livekit-client key provider of the connected room.
@internal
abstract interface class KeyProviderBackend {
  /// Sets [key] at [keyIndex], for [participantId] or as the shared key when
  /// it is null, and makes [keyIndex] the current index.
  Future<void> setKey(Uint8List key, {String? participantId, required int keyIndex});

  /// Ratchets the key at [keyIndex] and returns the new key.
  Future<Uint8List> ratchetKey({String? participantId, required int keyIndex});
}

class BaseKeyProvider implements KeyProvider {
  final Map<String, int> _latestSetIndex = {};
  int _latestSharedIndex = 0;
  final Map<String, Map<int, Uint8List>> _keys = {};

  int getLatestIndex(String participantId) {
    if (options.sharedKey) {
      return _latestSharedIndex;
    }
    return _latestSetIndex[participantId] ?? 0;
  }

  Uint8List? _sharedKey;
  final rtc.KeyProviderOptions options;

  /// Null when the keys go to a [KeyProviderBackend] instead.
  final rtc.KeyProvider? _keyProvider;

  /// The room's key provider while a room without a native key provider is
  /// connected.
  KeyProviderBackend? _backend;

  /// Not available on web, where E2EE runs in livekit-client.
  @override
  rtc.KeyProvider get keyProvider =>
      _keyProvider ?? (throw UnsupportedError('There is no native key provider on web, E2EE runs in livekit-client'));

  Uint8List? get sharedKey => _sharedKey;

  BaseKeyProvider(rtc.KeyProvider keyProvider, this.options) : _keyProvider = keyProvider;

  /// A key provider that keeps its keys in Dart and hands them to the
  /// [KeyProviderBackend] of the connected room.
  @internal
  BaseKeyProvider.forBackend(this.options) : _keyProvider = null;

  /// Hands every key set so far to [backend], and later keys as they are set.
  @internal
  Future<void> attachBackend(KeyProviderBackend backend) async {
    _backend = backend;
    if (options.sharedKey) {
      if (_sharedKey case final key?) await backend.setKey(key, keyIndex: _latestSharedIndex);
      return;
    }
    for (final MapEntry(key: participantId, value: keys) in _keys.entries) {
      // The current index goes last, a key set at an index becomes current.
      final latest = _latestSetIndex[participantId];
      final indexes = keys.keys.where((index) => _ringIndex(index) != latest).toList()
        ..addAll(keys.keys.where((index) => _ringIndex(index) == latest));
      for (final index in indexes) {
        await backend.setKey(keys[index]!, participantId: participantId, keyIndex: index);
      }
    }
  }

  @internal
  void detachBackend(KeyProviderBackend backend) {
    if (identical(_backend, backend)) _backend = null;
  }

  KeyProviderBackend _requireBackend() =>
      _backend ?? (throw StateError('Keys can only be ratcheted while the room is connected on web'));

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
    // On web the room runs E2EE in livekit-client, which gets the keys when
    // the room connects.
    if (kIsWeb) return BaseKeyProvider.forBackend(options);
    final keyProvider = await rtc.frameCryptorFactory.createDefaultKeyProvider(options);
    return BaseKeyProvider(keyProvider, options);
  }

  @override
  Future<void> setSharedKey(String key, {int? keyIndex}) async {
    _sharedKey = Uint8List.fromList(key.codeUnits);
    final index = keyIndex ?? 0;
    _latestSharedIndex = _ringIndex(index) ?? _latestSharedIndex;
    if (_keyProvider case final keyProvider?) {
      return keyProvider.setSharedKey(key: _sharedKey!, index: index);
    }
    await _backend?.setKey(_sharedKey!, keyIndex: index);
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

  @override
  Future<Uint8List> ratchetSharedKey({int? keyIndex}) async {
    if (_sharedKey == null) {
      throw Exception('shared key not set');
    }
    _sharedKey = switch (_keyProvider) {
      final keyProvider? => await keyProvider.ratchetSharedKey(index: keyIndex ?? 0),
      null => await _requireBackend().ratchetKey(keyIndex: keyIndex ?? 0),
    };
    return _sharedKey!;
  }

  @override
  Future<Uint8List> exportSharedKey({int? keyIndex}) async {
    if (_sharedKey == null) {
      throw Exception('shared key not set');
    }
    if (_keyProvider case final keyProvider?) {
      return keyProvider.exportSharedKey(index: keyIndex ?? 0);
    }
    // Without a native key provider Dart keeps only the latest shared key.
    return _sharedKey!;
  }

  @override
  Future<Uint8List> ratchetKey(String participantId, int? keyIndex) async {
    if (_keyProvider case final keyProvider?) {
      return keyProvider.ratchetKey(participantId: participantId, index: keyIndex ?? 0);
    }
    final key = await _requireBackend().ratchetKey(participantId: participantId, keyIndex: keyIndex ?? 0);
    (_keys[participantId] ??= {})[keyIndex ?? 0] = key;
    return key;
  }

  @override
  Future<Uint8List> exportKey(String participantId, int? keyIndex) async {
    if (_keyProvider case final keyProvider?) {
      return keyProvider.exportKey(participantId: participantId, index: keyIndex ?? 0);
    }
    return _keys[participantId]?[keyIndex ?? 0] ??
        (throw StateError('No key at index ${keyIndex ?? 0} for $participantId'));
  }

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
    if (_keyProvider case final keyProvider?) {
      await keyProvider.setKey(
        participantId: keyInfo.participantId,
        index: keyInfo.keyIndex,
        key: keyInfo.key,
      );
      return;
    }
    await _backend?.setKey(keyInfo.key, participantId: keyInfo.participantId, keyIndex: keyInfo.keyIndex);
  }

  @override
  Future<void> setSifTrailer(Uint8List trailer) async {
    // Without a native key provider the room applies the server's trailer
    // itself.
    await _keyProvider?.setSifTrailer(trailer: trailer);
  }
}
