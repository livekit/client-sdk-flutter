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
import 'dart:typed_data';

import 'package:dart_webrtc/dart_webrtc.dart' show MediaStreamTrackWeb;
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import '../../../exceptions.dart';
import '../../../options.dart';
import '../../../proto/livekit_models.pb.dart' as lk_models;
import '../../../proto/livekit_rtc.pb.dart' as lk_rtc;
import '../../../track/local/local.dart';
import '../../../types/other.dart';
import '../room_backend.dart';
import '../room_backend_event.dart';
import 'convert.dart';
import 'js_event_bridge.dart';
import 'livekit_js.dart';

/// [RoomBackend] on top of livekit-client, the LiveKit JS SDK.
///
/// livekit-client owns the signal connection, peer connections, reconnects
/// and simulcast. Dart keeps owning capture, rendering, adaptive stream
/// decisions and the participant model, so the public API is unchanged.
class JsRoomBackend implements RoomBackend {
  JsRoomBackend(this._sink);

  final RoomBackendSink _sink;

  JsRoom? _room;
  JsEventBridge? _events;

  /// The state livekit-client reports.
  ConnectionState _state = ConnectionState.disconnected;

  /// Where this backend is in its own connect and disconnect calls.
  _Phase _phase = _Phase.idle;

  final Map<String, JsLocalTrackPublication> _localPublications = {};

  @override
  ConnectionState get connectionState => _state;

  @override
  Future<void> prepareConnection(String url, String? token) async {
    final module = await LiveKitJs.load();
    final room = _room ?? LiveKitJs.createRoom(module, jsRoomOptions(const RoomOptions()));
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
    final room = LiveKitJs.createRoom(module, jsRoomOptions(roomOptions));
    _room = room;
    _events = JsEventBridge(
      room,
      _sink,
      onConnectionState: (state) => _state = state,
      reportsDisconnect: () => _phase == _Phase.connected,
    );
    _state = ConnectionState.connecting;
    _phase = _Phase.connecting;
    try {
      await room.connect(url.toJS, token.toJS, jsConnectOptions(connectOptions)).toDart;
    } catch (error) {
      _state = ConnectionState.disconnected;
      _phase = _Phase.idle;
      _disposeRoom();
      throw toConnectException(error);
    }
    _state = ConnectionState.connected;
    _phase = _Phase.connected;
    return RoomBackendJoin(
      room: roomInfoOf(room),
      localParticipant: participantInfoOf(room.localParticipant),
      otherParticipants: [
        for (final participant in jsMapValues(room.remoteParticipants)) participantInfoOf(participant as JsParticipant),
      ],
      serverVersion: room.serverInfo?.version?.toDart,
      serverRegion: room.serverInfo?.region?.toDart,
    );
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
    _phase = _Phase.leaving;
    try {
      await room.disconnect(false.toJS).toDart;
    } finally {
      _state = ConnectionState.disconnected;
      _phase = _Phase.idle;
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
    _events?.close();
    _events = null;
    _room = null;
    _localPublications.clear();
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
      'source': jsTrackSource(track.source),
      if (audioOptions != null) ...jsAudioPublishOptions(audioOptions),
      if (videoOptions != null) ...jsVideoPublishOptions(videoOptions, track.source),
    };
    final publication = await room.localParticipant.publishTrack(media.jsTrack, options.jsify() as JSObject).toDart;
    final info = trackInfoOf(publication);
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
}

enum _Phase { idle, connecting, connected, leaving }
