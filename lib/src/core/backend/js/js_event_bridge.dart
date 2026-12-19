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
import 'dart:js_interop';

import 'package:dart_webrtc/dart_webrtc.dart' show MediaStreamTrackWeb, MediaStreamWeb;
import 'package:web/web.dart' as web;

import '../../../e2ee/events.dart';
import '../../../logger.dart';
import '../../../types/other.dart';
import '../room_backend.dart';
import '../room_backend_event.dart';
import 'convert.dart';
import 'livekit_js.dart';

/// Turns the events of a livekit-client room into [RoomBackendEvent]s.
class JsEventBridge {
  JsEventBridge(
    this._room,
    this._sink, {
    required void Function(ConnectionState state) onConnectionState,
    required bool Function() reportsDisconnect,
    required void Function(JsLocalTrackPublication publication) onLocalTrackPublished,
    bool encryption = false,
  }) : _onConnectionState = onConnectionState,
       _reportsDisconnect = reportsDisconnect,
       _onLocalTrackPublished = onLocalTrackPublished {
    _listen();
    if (encryption) _listenToEncryption();
  }

  final JsRoom _room;
  final RoomBackendSink _sink;
  final void Function(ConnectionState state) _onConnectionState;

  /// Asked when livekit-client disconnects. False while the backend connects
  /// or leaves, those outcomes are reported by the call that caused them.
  final bool Function() _reportsDisconnect;

  /// Local publications belong to the backend, which knows which ones it
  /// published itself.
  final void Function(JsLocalTrackPublication publication) _onLocalTrackPublished;

  bool _closed = false;

  void close() {
    _closed = true;
    _room.removeAllListeners();
  }

  /// Builds and emits an event in a microtask.
  ///
  /// livekit-client announces a new participant before it stores the
  /// participant's info, within the same synchronous handler, so the info is
  /// read once that handler is done. Every event takes this path, which keeps
  /// them in order.
  void emitLater(String label, RoomBackendEvent Function() build) {
    scheduleMicrotask(() {
      if (_closed) return;
      final RoomBackendEvent event;
      try {
        event = build();
      } catch (error, stackTrace) {
        logger.warning('[JsRoomBackend] could not read $label: $error', error, stackTrace);
        return;
      }
      _sink(event);
    });
  }

  void _participantChanged(JsParticipant participant) =>
      emitLater('participant', () => ParticipantInfoChanged(participantInfoOf(participant)));

  void _roomChanged() => emitLater('room', () => RoomInfoChanged(roomInfoOf(_room)));

  void _listen() {
    _room
      ..onConnectionStateChanged((state) => _onConnectionState(connectionStateOf(state)))
      ..onSignalReconnecting(() => emitLater('resuming', () => const SessionResuming()))
      ..onReconnecting(() => emitLater('reconnecting', () => const SessionReconnecting()))
      ..onReconnected(() {
        // A full reconnect joins as a new participant session with a new sid,
        // and livekit-client updates its local participant without an event.
        _participantChanged(_room.localParticipant);
        emitLater('reconnected', () => const SessionReconnected());
      })
      ..onDisconnected((reason) {
        _onConnectionState(ConnectionState.disconnected);
        if (!_reportsDisconnect()) return;
        final mapped = disconnectReasonOf(reason);
        emitLater('disconnect', () => SessionEnded(mapped));
      })
      ..onParticipantConnected(_participantChanged)
      ..onParticipantActive(_participantChanged)
      ..onParticipantDisconnected((participant) {
        final identity = ParticipantIdentity(participant.identity);
        _encryptionStates.remove(identity);
        emitLater('participant left', () => ParticipantLeft(identity));
      })
      ..onTrackSubscribed((track, publication, participant) {
        _participantChanged(participant);
        final jsTrack = track.mediaStreamTrack;
        final event = RemoteTrackSubscribed(
          participantIdentity: ParticipantIdentity(participant.identity),
          trackSid: TrackSid(publication.trackSid),
          track: MediaStreamTrackWeb(jsTrack),
          stream: MediaStreamWeb(web.MediaStream([jsTrack].toJS), 'livekit-js'),
        );
        emitLater('track subscribed', () => event);
      })
      ..onTrackUnsubscribed((track, publication, participant) {
        final event = RemoteTrackUnsubscribed(
          participantIdentity: ParticipantIdentity(participant.identity),
          trackSid: TrackSid(publication.trackSid),
        );
        emitLater('track unsubscribed', () => event);
      })
      ..onTrackSubscriptionPermissionChanged((publication, status, participant) {
        final event = RemoteTrackSubscriptionAllowedChanged(
          participantIdentity: ParticipantIdentity(participant.identity),
          trackSid: TrackSid(publication.trackSid),
          allowed: status != 'not_allowed',
        );
        emitLater('track subscription permission', () => event);
      })
      ..onLocalTrackPublished(_onLocalTrackPublished)
      ..onActiveSpeakersChanged((speakers) {
        final event = ActiveSpeakersChanged([
          for (final speaker in speakers) RoomBackendSpeaker(sid: speaker.sid, level: speaker.audioLevel),
        ]);
        emitLater('active speakers', () => event);
      })
      ..onRoomMetadataChanged(_roomChanged)
      ..onRecordingStatusChanged(_roomChanged)
      ..onDataReceived((payload, participant, topic) {
        final event = DataPacketReceived(
          participantIdentity: ParticipantIdentity(participant?.identity ?? ''),
          payload: payload,
          topic: topic,
        );
        emitLater('data', () => event);
      });

    // Reading the whole info again lets the existing Dart update path work
    // out what changed.
    for (final event in JsParticipantInfoEvent.values) {
      _room.onParticipantInfoEvent(event, _participantChanged);
    }
  }

  /// The last encryption state reported for each participant. livekit-client
  /// reports a decryption error for every failed frame.
  final Map<String, E2EEState> _encryptionStates = {};

  void _reportEncryption(String identity, E2EEState state) {
    if (_encryptionStates[identity] == state) return;
    _encryptionStates[identity] = state;
    final participantIdentity = ParticipantIdentity(identity);
    emitLater(
      'encryption state',
      () => EncryptionStateChanged(participantIdentity: participantIdentity, state: state),
    );
  }

  /// livekit-client reports encryption per participant: on when its media is
  /// encrypted, which Dart reports as kOk, and errors, which name their reason
  /// at the start of the message. It reports no recovery from an error.
  void _listenToEncryption() {
    _room
      ..onParticipantEncryptionStatusChanged((enabled, participant) {
        // Turning encryption off has no state of its own on the Dart side.
        if (enabled) _reportEncryption(participant.identity, E2EEState.kOk);
      })
      ..onEncryptionError((message, participant) {
        if (participant == null) {
          logger.warning('[JsRoomBackend] encryption error: $message');
          return;
        }
        final local = participant.identity == _room.localParticipant.identity;
        final state = switch (message) {
          _ when message.startsWith('MissingKey') => E2EEState.kMissingKey,
          _ when message.startsWith('InvalidKey') => local ? E2EEState.kEncryptionFailed : E2EEState.kDecryptionFailed,
          _ => E2EEState.kInternalError,
        };
        _reportEncryption(participant.identity, state);
      });
  }
}
