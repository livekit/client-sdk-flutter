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

import '../../../extensions.dart';
import '../../../logger.dart';
import '../../../proto/livekit_models.pb.dart' as lk_models;
import '../../../types/other.dart';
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
  }) : _onConnectionState = onConnectionState,
       _reportsDisconnect = reportsDisconnect {
    _listen();
  }

  final JsRoom _room;
  final RoomBackendSink _sink;
  final void Function(ConnectionState state) _onConnectionState;

  /// Asked when livekit-client disconnects. False while the backend connects
  /// or leaves, those outcomes are reported by the call that caused them.
  final bool Function() _reportsDisconnect;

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
  void _emitLater(String label, RoomBackendEvent? Function() build) {
    scheduleMicrotask(() {
      if (_closed) return;
      final RoomBackendEvent? event;
      try {
        event = build();
      } catch (error, stackTrace) {
        logger.warning('[JsRoomBackend] could not read $label: $error', error, stackTrace);
        return;
      }
      if (event != null) _sink(event);
    });
  }

  void _participantChanged(JsParticipant participant) =>
      _emitLater('participant', () => ParticipantInfoChanged(participantInfoOf(participant)));

  void _listen() {
    // A listener that throws would throw into livekit-client's emit and break
    // the code that emitted, for example its signal message handler. Each
    // listener is guarded, and declares the exact number of arguments the
    // event passes, since dart2js throws on a call with fewer.
    void on(String event, JSFunction listener) => _room.on(event.toJS, listener);
    void guard(String event, void Function() body) {
      try {
        body();
      } catch (error, stackTrace) {
        logger.warning('[JsRoomBackend] $event listener failed: $error', error, stackTrace);
      }
    }

    on(
      'connectionStateChanged',
      ((JSString state) => guard('connectionStateChanged', () {
        _onConnectionState(switch (state.toDart) {
          'connected' => ConnectionState.connected,
          'connecting' => ConnectionState.connecting,
          'reconnecting' || 'signalReconnecting' => ConnectionState.reconnecting,
          _ => ConnectionState.disconnected,
        });
      })).toJS,
    );
    on('signalReconnecting', (() => _emitLater('resuming', () => const SessionResuming())).toJS);
    on('reconnecting', (() => _emitLater('reconnecting', () => const SessionReconnecting())).toJS);
    on('reconnected', (() => _emitLater('reconnected', () => const SessionReconnected())).toJS);
    on(
      'disconnected',
      ((JSAny? reason) => guard('disconnected', () {
        _onConnectionState(ConnectionState.disconnected);
        if (!_reportsDisconnect()) return;
        final value = reason.isA<JSNumber>() ? (reason as JSNumber).toDartInt : 0;
        final mapped = lk_models.DisconnectReason.valueOf(value)?.toSDKType() ?? DisconnectReason.unknown;
        _emitLater('disconnect', () => SessionEnded(mapped));
      })).toJS,
    );

    on(
      'participantConnected',
      ((JsParticipant participant) => guard('participantConnected', () => _participantChanged(participant))).toJS,
    );
    on(
      'participantActive',
      ((JsParticipant participant) => guard('participantActive', () => _participantChanged(participant))).toJS,
    );
    on(
      'participantDisconnected',
      ((JsParticipant participant) => guard('participantDisconnected', () {
        final identity = participant.identity.toDart;
        _emitLater('participant left', () => ParticipantLeft(identity));
      })).toJS,
    );

    // Each of these changes the participant's info and passes the
    // participant second. Reading the whole info again lets the existing Dart
    // update path work out what changed.
    for (final event in const [
      'trackPublished',
      'trackUnpublished',
      'trackMuted',
      'trackUnmuted',
      'participantMetadataChanged',
      'participantNameChanged',
      'participantAttributesChanged',
      'participantPermissionsChanged',
    ]) {
      on(
        event,
        ((JSAny? first, JsParticipant participant) => guard(event, () => _participantChanged(participant))).toJS,
      );
    }

    on(
      'trackSubscribed',
      ((JsTrack track, JsTrackPublication publication, JsParticipant participant) => guard('trackSubscribed', () {
        _participantChanged(participant);
        final jsTrack = track.mediaStreamTrack;
        final event = RemoteTrackSubscribed(
          participantIdentity: participant.identity.toDart,
          trackSid: publication.trackSid.toDart,
          track: MediaStreamTrackWeb(jsTrack),
          stream: MediaStreamWeb(web.MediaStream([jsTrack].toJS), 'livekit-js'),
        );
        _emitLater('track subscribed', () => event);
      })).toJS,
    );
    on(
      'trackUnsubscribed',
      ((JsTrack track, JsTrackPublication publication, JsParticipant participant) => guard('trackUnsubscribed', () {
        final event = RemoteTrackUnsubscribed(
          participantIdentity: participant.identity.toDart,
          trackSid: publication.trackSid.toDart,
        );
        _emitLater('track unsubscribed', () => event);
      })).toJS,
    );

    on(
      'activeSpeakersChanged',
      ((JSArray<JsParticipant> speakers) => guard('activeSpeakersChanged', () {
        final list = [
          for (final speaker in speakers.toDart)
            RoomBackendSpeaker(sid: speaker.sid.toDart, level: speaker.audioLevel.toDartDouble),
        ];
        _emitLater('active speakers', () => ActiveSpeakersChanged(list));
      })).toJS,
    );

    void roomChanged() => _emitLater('room', () => RoomInfoChanged(roomInfoOf(_room)));
    on('roomMetadataChanged', ((JSAny? _) => guard('roomMetadataChanged', roomChanged)).toJS);
    on('recordingStatusChanged', ((JSAny? _) => guard('recordingStatusChanged', roomChanged)).toJS);

    on(
      'dataReceived',
      ((JSUint8Array payload, JsParticipant? participant, JSAny? kind, JSString? topic) => guard('dataReceived', () {
        final event = DataPacketReceived(
          participantIdentity: participant?.identity.toDart ?? '',
          payload: payload.toDart,
          topic: topic?.toDart,
        );
        _emitLater('data', () => event);
      })).toJS,
    );
  }
}
