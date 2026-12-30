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
//
// Modified 2026-12-26 (itswork-app): Added idempotent
// E2EEManager.dispose() retirement over owned DataPacketCryptor, FrameCryptor
// instances, and room listener with post-disposal / in-flight creation guards.

import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb;

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:meta/meta.dart';

import '../core/room.dart';
import '../events.dart';
import '../extensions.dart';
import '../logger.dart';
import '../managers/event.dart';
import '../utils.dart';
import 'events.dart';
import 'key_provider.dart';
import 'options.dart';

class E2EEManager {
  Room? _room;
  final Map<Map<String, String>, FrameCryptor> _frameCryptors = {};
  final BaseKeyProvider _keyProvider;
  final Algorithm _algorithm = Algorithm.kAesGcm;
  DataPacketCryptor? _dataPacketCryptor;
  bool _enabled = true;
  bool _encryptionEnabled = false;
  bool _disposed = false;
  Future<void>? _disposeFuture;
  Future<void>? _inFlightSetup;
  final Set<Future<void>> _inFlightTrackCryptors = {};
  EventsListener<RoomEvent>? _listener;
  E2EEManager(this._keyProvider, {bool dcEncryptionEnabled = false}) {
    _encryptionEnabled = dcEncryptionEnabled;
  }

  @internal
  Future<void> setup(Room room) async {
    if (_disposed) {
      throw StateError('E2EEManager has been disposed');
    }
    if (_room != room) {
      final setupFuture = _setupRoom(room);
      _inFlightSetup = setupFuture;
      try {
        await setupFuture;
      } finally {
        if (identical(_inFlightSetup, setupFuture)) {
          _inFlightSetup = null;
        }
      }
    }
  }

  Future<void> _setupRoom(Room room) async {
    await _cleanUp();
    if (_disposed) {
      return;
    }
    _room = room;
    _listener = _room!.createListener();
    _listener!
      ..on<LocalTrackPublishedEvent>((event) async {
        if (_disposed || !identical(_room, room)) {
          return;
        }
        if (event.publication.encryptionType == EncryptionType.kNone ||
            isAV1Codec(event.publication.track?.codec ?? '')) {
          // no need to setup frame cryptor
          return;
        }
        await _trackCryptorOp(() async {
          if (_disposed || !identical(_room, room)) {
            return;
          }
          final frameCryptor = await _addRtpSender(
            room: room,
            sender: event.publication.track!.sender!,
            identity: event.participant.identity,
            sid: event.publication.sid,
          );
          if (frameCryptor == null || _disposed || !identical(_room, room)) {
            return;
          }
          if (kIsWeb && event.publication.track!.codec != null) {
            await frameCryptor.updateCodec(event.publication.track!.codec!);
          }
          if (_disposed || !identical(_room, room)) {
            return;
          }
          frameCryptor.onFrameCryptorStateChanged = (trackId, state) {
            if (_disposed || !identical(_room, room)) {
              return;
            }
            if (kDebugMode) {
              print('Sender::onFrameCryptorStateChanged: $state, trackId:  $trackId');
            }
            final participant = event.participant;
            [event.participant.events, participant.room.events].emit(
              TrackE2EEStateEvent(
                participant: participant,
                publication: event.publication,
                state: _e2eeStateFromFrameCryptoState(state),
              ),
            );
          };
        });
      })
      ..on<LocalTrackUnpublishedEvent>((event) async {
        if (_disposed) {
          return;
        }
        for (var key in _frameCryptors.keys.toList()) {
          if (key.keys.first == event.participant.identity && key.values.first == event.publication.sid) {
            final frameCryptor = _frameCryptors.remove(key);
            await frameCryptor?.setEnabled(false);
            await frameCryptor?.dispose();
          }
        }
      })
      ..on<TrackSubscribedEvent>((event) async {
        if (_disposed || !identical(_room, room)) {
          return;
        }
        final codec = event.publication.mimeType.split('/')[1];
        if (event.publication.encryptionType == EncryptionType.kNone || isAV1Codec(codec)) {
          // no need to setup frame cryptor
          return;
        }
        await _trackCryptorOp(() async {
          if (_disposed || !identical(_room, room)) {
            return;
          }
          final frameCryptor = await _addRtpReceiver(
            room: room,
            receiver: event.track.receiver!,
            identity: event.participant.identity,
            sid: event.publication.sid,
          );
          if (frameCryptor == null || _disposed || !identical(_room, room)) {
            return;
          }
          if (kIsWeb) {
            await frameCryptor.updateCodec(codec.toLowerCase());
          }
          if (_disposed || !identical(_room, room)) {
            return;
          }
          frameCryptor.onFrameCryptorStateChanged = (trackId, state) {
            if (_disposed || !identical(_room, room)) {
              return;
            }
            if (kDebugMode) {
              print('Receiver::onFrameCryptorStateChanged: $state, trackId: $trackId');
            }
            final participant = event.participant;
            [event.participant.events, participant.room.events].emit(
              TrackE2EEStateEvent(
                participant: participant,
                publication: event.publication,
                state: _e2eeStateFromFrameCryptoState(state),
              ),
            );
          };
        });
      })
      ..on<TrackUnsubscribedEvent>((event) async {
        if (_disposed) {
          return;
        }
        for (var key in _frameCryptors.keys.toList()) {
          if (key.keys.first == event.participant.identity && key.values.first == event.publication.sid) {
            final frameCryptor = _frameCryptors.remove(key);
            await frameCryptor?.setEnabled(false);
            await frameCryptor?.dispose();
          }
        }
      });
    if (_dataPacketCryptor == null && !_disposed && identical(_room, room)) {
      final created = await dataPacketCryptorFactory.createDataPacketCryptor(
        algorithm: _algorithm,
        keyProvider: _keyProvider.keyProvider,
      );
      if (_disposed || !identical(_room, room)) {
        try {
          await created.dispose();
        } catch (_) {}
        return;
      }
      _dataPacketCryptor = created;
    }
  }

  Future<void> _trackCryptorOp(Future<void> Function() action) {
    final op = action();
    _inFlightTrackCryptors.add(op);
    return op.whenComplete(() {
      _inFlightTrackCryptors.remove(op);
    });
  }

  BaseKeyProvider get keyProvider => _keyProvider;

  Future<void> ratchetKey({String? participantId, int? keyIndex}) async {
    if (_disposed) {
      throw StateError('E2EEManager has been disposed');
    }
    if (participantId != null) {
      await _keyProvider.ratchetKey(participantId, keyIndex);
    } else {
      await _keyProvider.ratchetSharedKey(keyIndex: keyIndex);
    }
  }

  Future<void> _runDispose() async {
    final setupFuture = _inFlightSetup;
    if (setupFuture != null) {
      try {
        await setupFuture;
      } catch (_) {}
    }
    while (_inFlightTrackCryptors.isNotEmpty) {
      final pending = _inFlightTrackCryptors.toList();
      await Future.wait(pending.map((f) => f.catchError((_) {})));
    }
    await _cleanUp();
  }

  Future<void> _cleanUp() async {
    final listener = _listener;
    _listener = null;
    if (listener != null) {
      try {
        await listener.cancelAll();
      } catch (_) {}
      try {
        await listener.dispose();
      } catch (_) {}
    }

    final frameCryptors = _frameCryptors.values.toList();
    _frameCryptors.clear();
    for (var frameCryptor in frameCryptors) {
      try {
        await frameCryptor.setEnabled(false);
      } catch (_) {}
      try {
        await frameCryptor.dispose();
      } catch (_) {}
    }

    final dataPacketCryptor = _dataPacketCryptor;
    _dataPacketCryptor = null;
    if (dataPacketCryptor != null) {
      try {
        await dataPacketCryptor.dispose();
      } catch (_) {
        logger.warning('Failed to dispose data packet cryptor');
      }
    }
  }

  Future<FrameCryptor?> _addRtpSender({
    required Room room,
    required RTCRtpSender sender,
    required String identity,
    required String sid,
  }) async {
    if (_disposed || !identical(_room, room)) {
      return null;
    }
    final frameCryptor = await frameCryptorFactory.createFrameCryptorForRtpSender(
      participantId: identity,
      sender: sender,
      algorithm: _algorithm,
      keyProvider: _keyProvider.keyProvider,
    );
    if (_disposed || !identical(_room, room)) {
      try {
        await frameCryptor.setEnabled(false);
      } catch (_) {}
      try {
        await frameCryptor.dispose();
      } catch (_) {}
      return null;
    }
    _frameCryptors[{identity: sid}] = frameCryptor;
    await frameCryptor.setEnabled(_enabled);
    if (_disposed || !identical(_room, room)) {
      return null;
    }
    logger.info('_addRtpSender, setKeyIndex: ${_keyProvider.getLatestIndex(identity)}');
    await frameCryptor.setKeyIndex(_keyProvider.getLatestIndex(identity));
    if (_disposed || !identical(_room, room)) {
      return null;
    }
    return frameCryptor;
  }

  Future<FrameCryptor?> _addRtpReceiver({
    required Room room,
    required RTCRtpReceiver receiver,
    required String identity,
    required String sid,
  }) async {
    if (_disposed || !identical(_room, room)) {
      return null;
    }
    final frameCryptor = await frameCryptorFactory.createFrameCryptorForRtpReceiver(
      participantId: identity,
      receiver: receiver,
      algorithm: _algorithm,
      keyProvider: _keyProvider.keyProvider,
    );
    if (_disposed || !identical(_room, room)) {
      try {
        await frameCryptor.setEnabled(false);
      } catch (_) {}
      try {
        await frameCryptor.dispose();
      } catch (_) {}
      return null;
    }
    _frameCryptors[{identity: sid}] = frameCryptor;
    await frameCryptor.setEnabled(_enabled);
    if (_disposed || !identical(_room, room)) {
      return null;
    }
    logger.info('_addRtpReceiver, setKeyIndex: ${_keyProvider.getLatestIndex(identity)}');
    await frameCryptor.setKeyIndex(_keyProvider.getLatestIndex(identity));
    if (_disposed || !identical(_room, room)) {
      return null;
    }
    return frameCryptor;
  }

  /// Enable/Disable frame crypto for the sender and receiver.
  /// @param enabled true to enable, false to disable
  /// if false, the frame cryptor will pass through frames and
  /// without encryption/decryption
  Future<void> setEnabled(bool enabled) async {
    if (_disposed) {
      return;
    }
    _enabled = enabled;
    for (var frameCryptor in _frameCryptors.entries.toList()) {
      await frameCryptor.value.setEnabled(enabled);
    }
  }

  /// Sets the key index for the encryptors of the participant.
  /// @param keyIndex the key index to set
  /// @param participantIdentity the identity of the participant,
  /// if null, use local participant.
  Future<void> setKeyIndex(int keyIndex, {String? participantIdentity}) async {
    if (_disposed) {
      return;
    }
    participantIdentity ??= _room?.localParticipant?.identity;
    for (var item in _frameCryptors.entries.toList()) {
      if (item.key.keys.first == participantIdentity) {
        await item.value.setKeyIndex(keyIndex);
      }
    }
  }

  /// Get the key index for the encryptors of the participant.
  /// @param identity the identity of the participant,
  /// if null, use local participant.
  /// @return the key index and -1 if not found
  Future<int> getKeyIndex(String? participantIdentity) async {
    if (_disposed) {
      return -1;
    }
    participantIdentity ??= _room?.localParticipant?.identity;
    for (var item in _frameCryptors.entries.toList()) {
      if (item.key.keys.first == participantIdentity) {
        return await item.value.keyIndex;
      }
    }
    return -1;
  }

  E2EEState _e2eeStateFromFrameCryptoState(FrameCryptorState state) {
    switch (state) {
      case FrameCryptorState.FrameCryptorStateNew:
        return E2EEState.kNew;
      case FrameCryptorState.FrameCryptorStateOk:
        return E2EEState.kOk;
      case FrameCryptorState.FrameCryptorStateMissingKey:
        return E2EEState.kMissingKey;
      case FrameCryptorState.FrameCryptorStateEncryptionFailed:
        return E2EEState.kEncryptionFailed;
      case FrameCryptorState.FrameCryptorStateDecryptionFailed:
        return E2EEState.kDecryptionFailed;
      case FrameCryptorState.FrameCryptorStateInternalError:
        return E2EEState.kInternalError;
      case FrameCryptorState.FrameCryptorStateKeyRatcheted:
        return E2EEState.kKeyRatcheted;
    }
  }

  bool get isDataChannelEncryptionEnabled => !_disposed && _enabled && _encryptionEnabled;

  @internal
  Future<Uint8List?> handleEncryptedData({
    required Uint8List data,
    required Uint8List iv,
    required String participantIdentity,
    required int keyIndex,
  }) async {
    if (_disposed || _dataPacketCryptor == null) {
      throw Exception('DataPacketCryptor is not initialized');
    }
    try {
      final decryptedData = await _dataPacketCryptor!.decrypt(
        participantId: participantIdentity,
        encryptedPacket: EncryptedPacket(data: data, keyIndex: keyIndex, iv: iv),
      );
      return decryptedData;
    } catch (e) {
      logger.warning('handleEncryptedData error: $e');
      return null;
    }
  }

  @internal
  Future<EncryptedPacket> encryptData({required Uint8List data}) async {
    final participantId = _room?.localParticipant?.identity;
    if (_disposed || participantId == null || _dataPacketCryptor == null) {
      throw Exception('DataPacketCryptor is not initialized');
    }
    return await _dataPacketCryptor!.encrypt(
      participantId: participantId,
      keyIndex: _keyProvider.getLatestIndex(participantId),
      data: data,
    );
  }
}

/// Internal ownership lifecycle. This is an extension so existing implementations
/// of E2EEManager do not gain new required interface methods.
@internal
extension E2EEManagerLifecycle on E2EEManager {
  bool get isDisposed => _disposed;

  /// Retire only SDK-owned cryptors and listeners, not the caller-owned key provider.
  Future<void> dispose() {
    _disposed = true;
    _room = null;
    return _disposeFuture ??= _runDispose();
  }
}
