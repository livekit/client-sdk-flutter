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
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:dart_webrtc/dart_webrtc.dart' show MediaStreamTrackWeb, MediaStreamWeb;
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:web/web.dart' as web;

import '../../../exceptions.dart';
import '../../../extensions.dart';
import '../../../logger.dart';
import '../../../options.dart';
import '../../../proto/livekit_models.pb.dart' as lk_models;
import '../../../proto/livekit_rtc.pb.dart' as lk_rtc;
import '../../../track/local/local.dart';
import '../../../types/other.dart';
import '../room_backend.dart';
import 'livekit_js.dart';

/// [RoomBackend] on top of livekit-client, the LiveKit JS SDK.
///
/// livekit-client owns the signal connection, peer connections, reconnects
/// and simulcast. Dart keeps owning capture, rendering, adaptive stream
/// decisions and the participant model, so the public API is unchanged.
class JsRoomBackend implements RoomBackend {
  JsRoomBackend(this._delegate);

  final RoomBackendDelegate _delegate;

  JsRoom? _room;
  ConnectionState _state = ConnectionState.disconnected;

  /// Set while [disconnect] runs, so the disconnect it causes is not reported.
  bool _leaving = false;

  /// Set while [connect] runs. A failed connect is reported by the exception
  /// [connect] throws, not as a disconnect.
  bool _connecting = false;

  /// Holds events back until [releaseEvents].
  Completer<void> _gate = Completer<void>()..complete();

  /// Delivers events one at a time, in order.
  Future<void> _tail = Future<void>.value();

  final Map<String, JsLocalTrackPublication> _localPublications = {};

  @override
  ConnectionState get connectionState => _state;

  @override
  Future<void> prepareConnection(String url, String? token) async {
    final module = await LiveKitJs.load();
    final room = _room ?? LiveKitJs.createRoom(module, _jsRoomOptions(const RoomOptions()));
    await room.prepareConnection(url.toJS, token?.toJS).toDart;
  }

  @override
  Future<RoomBackendJoin> connect(
    String url,
    String token, {
    required ConnectOptions connectOptions,
    required RoomOptions roomOptions,
  }) async {
    final module = await LiveKitJs.load();
    _disposeRoom();
    final room = LiveKitJs.createRoom(module, _jsRoomOptions(roomOptions));
    _room = room;
    _leaving = false;
    _gate = Completer<void>();
    _listen(room);
    _state = ConnectionState.connecting;
    _connecting = true;
    try {
      await room.connect(url.toJS, token.toJS, _jsConnectOptions(connectOptions)).toDart;
    } catch (error) {
      _state = ConnectionState.disconnected;
      _disposeRoom();
      throw _toConnectException(error);
    } finally {
      _connecting = false;
    }
    _state = ConnectionState.connected;
    return RoomBackendJoin(
      room: _roomInfo(room),
      localParticipant: _participantInfo(room.localParticipant),
      otherParticipants: [
        for (final participant in jsMapValues(room.remoteParticipants)) _participantInfo(participant as JsParticipant),
      ],
      serverVersion: room.serverInfo?.version?.toDart,
      serverRegion: room.serverInfo?.region?.toDart,
    );
  }

  @override
  void releaseEvents() {
    if (!_gate.isCompleted) _gate.complete();
  }

  @override
  Future<String> getSid() async {
    final room = _room;
    if (room == null) return '';
    return (await room.getSid().toDart).toDart;
  }

  @override
  Future<void> simulateScenario(String scenario) => _requireRoom().simulateScenario(scenario.toJS).toDart;

  @override
  Future<void> disconnect() async {
    final room = _room;
    if (room == null) return;
    _leaving = true;
    try {
      await room.disconnect(false.toJS).toDart;
    } finally {
      _state = ConnectionState.disconnected;
      _disposeRoom();
    }
  }

  @override
  Future<void> dispose() async {
    if (_state != ConnectionState.disconnected) {
      await disconnect();
    }
    _disposeRoom();
  }

  void _disposeRoom() {
    _room?.removeAllListeners();
    _room = null;
    _localPublications.clear();
    releaseEvents();
  }

  // Local participant

  @override
  Future<lk_models.TrackInfo> publishTrack(
    LocalTrack track, {
    required String name,
    AudioPublishOptions? audioOptions,
    VideoPublishOptions? videoOptions,
  }) async {
    final room = _requireRoom();
    final media = track.mediaStreamTrack;
    if (media is! MediaStreamTrackWeb) {
      throw UnsupportedError('Only browser media tracks can be published on web');
    }
    final options = <String, Object?>{
      'name': name,
      'source': _jsSource(track.source),
      if (audioOptions != null) ..._jsAudioPublishOptions(audioOptions),
      if (videoOptions != null) ..._jsVideoPublishOptions(videoOptions, track.source),
    };
    final publication = await room.localParticipant.publishTrack(media.jsTrack, options.jsify() as JSObject).toDart;
    final info = _trackInfo(publication);
    _localPublications[info.sid] = publication;
    return info;
  }

  @override
  Future<void> replaceTrack(String trackSid, rtc.MediaStreamTrack track) async {
    final publication = _localPublications[trackSid];
    final jsTrack = publication?.track;
    if (jsTrack == null) return;
    if (track is! MediaStreamTrackWeb) {
      throw UnsupportedError('Only browser media tracks can be published on web');
    }
    await jsTrack.replaceTrack(track.jsTrack, true.toJS).toDart;
  }

  @override
  Future<void> unpublishTrack(String trackSid) async {
    final publication = _localPublications.remove(trackSid);
    final jsTrack = publication?.track;
    final room = _room;
    if (jsTrack == null || room == null) return;
    // Dart owns capture and decides whether the track stops.
    await room.localParticipant.unpublishTrack(jsTrack, false.toJS).toDart;
  }

  @override
  Future<void> setTrackMuted(String trackSid, bool muted) async {
    final publication = _localPublications[trackSid];
    if (publication == null) return;
    await (muted ? publication.mute() : publication.unmute()).toDart;
  }

  @override
  Future<void> publishData(
    List<int> data, {
    required bool reliable,
    List<String>? destinationIdentities,
    String? topic,
  }) async {
    final options = <String, Object?>{
      'reliable': reliable,
      'destinationIdentities': ?destinationIdentities,
      'topic': ?topic,
    };
    await _requireRoom().localParticipant
        .publishData(Uint8List.fromList(data).toJS, options.jsify() as JSObject)
        .toDart;
  }

  @override
  Future<void> setMetadata(String metadata) => _requireRoom().localParticipant.setMetadata(metadata.toJS).toDart;

  @override
  Future<void> setName(String name) => _requireRoom().localParticipant.setName(name.toJS).toDart;

  @override
  Future<void> setAttributes(Map<String, String> attributes) =>
      _requireRoom().localParticipant.setAttributes(attributes.jsify() as JSObject).toDart;

  // Remote participants

  @override
  void setSubscribed(String participantIdentity, String trackSid, bool subscribed) {
    _remotePublication(participantIdentity, trackSid)?.setSubscribed(subscribed.toJS);
  }

  @override
  void updateTrackSettings(String participantIdentity, lk_rtc.UpdateTrackSettings settings) {
    for (final trackSid in settings.trackSids) {
      final publication = _remotePublication(participantIdentity, trackSid);
      if (publication == null) continue;
      // livekit-client runs with its own adaptive stream off, so these
      // requests are what the server gets.
      publication.setEnabled((!settings.disabled).toJS);
      if (settings.hasWidth() && settings.hasHeight()) {
        publication.setVideoDimensions({'width': settings.width, 'height': settings.height}.jsify() as JSObject);
      } else if (settings.hasQuality()) {
        publication.setVideoQuality(settings.quality.value.toJS);
      }
      if (settings.hasFps() && settings.fps > 0) {
        publication.setVideoFPS(settings.fps.toJS);
      }
    }
  }

  JsRemoteTrackPublication? _remotePublication(String participantIdentity, String trackSid) {
    final participant = _room?.getParticipantByIdentity(participantIdentity.toJS);
    if (participant == null) return null;
    return jsMapGet(participant.trackPublications, trackSid) as JsRemoteTrackPublication?;
  }

  JsRoom _requireRoom() {
    final room = _room;
    if (room == null || _state == ConnectionState.disconnected) {
      throw UnexpectedConnectionState('Room is not connected');
    }
    return room;
  }

  // Events

  void _enqueue(String label, Future<void> Function() task) {
    final gate = _gate.future;
    _tail = _tail.then((_) => gate).then((_) => task()).catchError((Object error, StackTrace stackTrace) {
      logger.warning('[JsRoomBackend] $label failed: $error', error, stackTrace);
    });
  }

  /// Queues a snapshot of [participant]. The info is read when the task
  /// runs, not now: livekit-client announces a new participant before it
  /// stores the participant's info, and the latest info is what Dart needs.
  void _snapshot(JsParticipant participant) {
    _enqueue('participant update', () async {
      final lk_models.ParticipantInfo info;
      try {
        info = _participantInfo(participant);
      } catch (error) {
        logger.warning('[JsRoomBackend] could not read participant: $error');
        return;
      }
      await _delegate.onParticipantUpdates([info]);
    });
  }

  void _listen(JsRoom room) {
    // A listener that throws would throw into livekit-client's emit and break
    // the code that emitted, for example its signal message handler. Each
    // listener is guarded, and declares the exact number of arguments the
    // event passes, since dart2js throws on a call with fewer.
    void on(String event, JSFunction listener) => room.on(event.toJS, listener);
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
        _state = switch (state.toDart) {
          'connected' => ConnectionState.connected,
          'connecting' => ConnectionState.connecting,
          'reconnecting' || 'signalReconnecting' => ConnectionState.reconnecting,
          _ => ConnectionState.disconnected,
        };
      })).toJS,
    );
    on('signalReconnecting', (() => _enqueue('resuming', () async => _delegate.onResuming())).toJS);
    on('reconnecting', (() => _enqueue('reconnecting', () async => _delegate.onReconnecting())).toJS);
    on('reconnected', (() => _enqueue('reconnected', () async => _delegate.onReconnected())).toJS);
    on(
      'disconnected',
      ((JSAny? reason) => guard('disconnected', () {
        _state = ConnectionState.disconnected;
        if (_leaving || _connecting) return;
        final value = reason.isA<JSNumber>() ? (reason as JSNumber).toDartInt : 0;
        final mapped = lk_models.DisconnectReason.valueOf(value)?.toSDKType() ?? DisconnectReason.unknown;
        _enqueue('disconnected', () => _delegate.onDisconnected(mapped));
      })).toJS,
    );

    on(
      'participantConnected',
      ((JsParticipant participant) => guard('participantConnected', () => _snapshot(participant))).toJS,
    );
    on(
      'participantActive',
      ((JsParticipant participant) => guard('participantActive', () => _snapshot(participant))).toJS,
    );
    on(
      'participantDisconnected',
      ((JsParticipant participant) => guard('participantDisconnected', () {
        final identity = participant.identity.toDart;
        _enqueue('participant disconnected', () => _delegate.onParticipantDisconnected(identity));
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
        ((JSAny? first, JsParticipant participant) => guard(event, () => _snapshot(participant))).toJS,
      );
    }

    on(
      'trackSubscribed',
      ((JsTrack track, JsTrackPublication publication, JsParticipant participant) => guard('trackSubscribed', () {
        _snapshot(participant);
        final identity = participant.identity.toDart;
        final trackSid = publication.trackSid.toDart;
        final jsTrack = track.mediaStreamTrack;
        final mediaTrack = MediaStreamTrackWeb(jsTrack);
        final stream = MediaStreamWeb(web.MediaStream([jsTrack].toJS), 'livekit-js');
        _enqueue('track subscribed', () => _delegate.onTrackSubscribed(identity, trackSid, mediaTrack, stream));
      })).toJS,
    );
    on(
      'trackUnsubscribed',
      ((JsTrack track, JsTrackPublication publication, JsParticipant participant) => guard('trackUnsubscribed', () {
        final identity = participant.identity.toDart;
        final trackSid = publication.trackSid.toDart;
        _enqueue('track unsubscribed', () => _delegate.onTrackUnsubscribed(identity, trackSid));
      })).toJS,
    );

    on(
      'activeSpeakersChanged',
      ((JSArray<JsParticipant> speakers) => guard('activeSpeakersChanged', () {
        final list = [
          for (final speaker in speakers.toDart)
            RoomBackendSpeaker(sid: speaker.sid.toDart, level: speaker.audioLevel.toDartDouble),
        ];
        _enqueue('active speakers', () async => _delegate.onActiveSpeakers(list));
      })).toJS,
    );

    void roomChanged() {
      final info = _roomInfo(room);
      _enqueue('room update', () async => _delegate.onRoomUpdate(info));
    }

    on('roomMetadataChanged', ((JSAny? _) => guard('roomMetadataChanged', roomChanged)).toJS);
    on('recordingStatusChanged', ((JSAny? _) => guard('recordingStatusChanged', roomChanged)).toJS);

    on(
      'dataReceived',
      ((JSUint8Array payload, JsParticipant? participant, JSAny? kind, JSString? topic) => guard('dataReceived', () {
        final identity = participant?.identity.toDart ?? '';
        final data = payload.toDart;
        final topicValue = topic?.toDart;
        _enqueue('data received', () async => _delegate.onDataReceived(identity, data, topicValue));
      })).toJS,
    );
  }
}

// Conversions

lk_models.ParticipantInfo _participantInfo(JsParticipant participant) {
  // livekit-client keeps the server's ParticipantInfo in a protected field.
  // Reading it gives Dart the exact same model as the native path.
  final info = participant['participantInfo'] as JsProtoMessage?;
  if (info == null) {
    throw StateError(
      'livekit-client participant ${participant.identity.toDart} has no participantInfo, '
      'this livekit-client version is not supported',
    );
  }
  return lk_models.ParticipantInfo.fromBuffer(info.toBinary().toDart);
}

lk_models.TrackInfo _trackInfo(JsTrackPublication publication) {
  final info = publication.trackInfo;
  if (info == null) {
    throw StateError('livekit-client publication ${publication.trackSid.toDart} has no trackInfo');
  }
  return lk_models.TrackInfo.fromBuffer(info.toBinary().toDart);
}

lk_models.Room _roomInfo(JsRoom room) {
  final info = room['roomInfo'] as JsProtoMessage?;
  if (info != null) {
    return lk_models.Room.fromBuffer(info.toBinary().toDart);
  }
  return lk_models.Room(
    name: room.name.toDart,
    metadata: room.metadata?.toDart,
    activeRecording: room.isRecording.toDart,
  );
}

JSObject _jsRoomOptions(RoomOptions options) =>
    <String, Object?>{
          // Dart decides what each video view needs and forwards it through
          // updateTrackSettings, so the JS side must not apply its own.
          'adaptiveStream': false,
          'dynacast': options.dynacast,
          // Dart owns capture, unpublishing never stops a track on the JS side.
          'stopLocalTrackOnUnpublish': false,
        }.jsify()
        as JSObject;

JSObject _jsConnectOptions(ConnectOptions options) =>
    <String, Object?>{
          'autoSubscribe': options.autoSubscribe,
        }.jsify()
        as JSObject;

String _jsSource(TrackSource source) => switch (source) {
  TrackSource.camera => 'camera',
  TrackSource.microphone => 'microphone',
  TrackSource.screenShareVideo => 'screen_share',
  TrackSource.screenShareAudio => 'screen_share_audio',
  TrackSource.unknown => 'unknown',
};

Map<String, Object?> _jsAudioPublishOptions(AudioPublishOptions options) => {
  'dtx': options.dtx,
  if (options.red != null) 'red': options.red,
  if (options.encoding != null) 'audioPreset': {'maxBitrate': options.encoding!.maxBitrate},
  if (options.stream != null) 'stream': options.stream,
  if (options.preConnect) 'preConnectBuffer': true,
};

Map<String, Object?> _jsVideoPublishOptions(VideoPublishOptions options, TrackSource source) {
  final encoding = source == TrackSource.screenShareVideo ? options.screenShareEncoding : options.videoEncoding;
  return {
    'videoCodec': options.videoCodec,
    'simulcast': options.simulcast,
    if (encoding != null) 'videoEncoding': {'maxBitrate': encoding.maxBitrate, 'maxFramerate': encoding.maxFramerate},
    if (options.scalabilityMode != null) 'scalabilityMode': options.scalabilityMode,
    if (!options.backupVideoCodec.enabled) 'backupCodec': false,
    if (options.stream != null) 'stream': options.stream,
  };
}

ConnectException _toConnectException(Object error) {
  // livekit-client rejects with a ConnectionError, which arrives here as the JS
  // object itself. Anything else falls back to its string form.
  // ignore: invalid_runtime_check_with_js_interop_types
  if (error is JSObject) {
    final message = (error['message'] as JSString?)?.toDart ?? 'could not connect';
    final status = (error['status'] as JSNumber?)?.toDartInt ?? 0;
    final reason = switch ((error['reasonName'] as JSString?)?.toDart) {
      'NotAllowed' => ConnectionErrorReason.NotAllowed,
      'ServerUnreachable' || 'ServiceNotFound' => ConnectionErrorReason.ServiceNotFound,
      'Timeout' => ConnectionErrorReason.Timeout,
      _ => ConnectionErrorReason.InternalError,
    };
    return ConnectException(message, reason: reason, statusCode: status);
  }
  return ConnectException(error.toString(), reason: ConnectionErrorReason.InternalError);
}
