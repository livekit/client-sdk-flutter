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

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../../options.dart';
import '../../proto/livekit_models.pb.dart' as lk_models;
import '../../proto/livekit_rtc.pb.dart' as lk_rtc;
import '../../track/local/local.dart';
import '../../types/other.dart';

/// A transport that runs a room session for [Room] instead of the Dart
/// engine.
///
/// The Dart engine (signal client, peer connections, negotiation) is the
/// default on every platform. A backend replaces it with an implementation
/// that owns the session itself and reports state back through
/// [RoomBackendDelegate]. Room, participants and publications keep their
/// existing logic and public API and only hand the wire level work to the
/// backend.
///
/// The vocabulary is the LiveKit protocol: snapshots arrive as
/// [lk_models.ParticipantInfo], [lk_models.TrackInfo] and [lk_models.Room],
/// so the existing update paths apply them unchanged. The web backend gets
/// them from livekit-client. A Rust core backend would get them from the
/// core's own models.
@internal
abstract class RoomBackend {
  /// Current state of the session.
  ConnectionState get connectionState;

  /// Warms up DNS and TLS for [url], as [Room.prepareConnection] does.
  Future<void> prepareConnection(String url, String? token);

  /// Connects and returns the join snapshot.
  ///
  /// Events that happen after the join are held until [releaseEvents] is
  /// called, so the caller can apply the snapshot first.
  Future<RoomBackendJoin> connect(
    String url,
    String token, {
    required ConnectOptions connectOptions,
    required RoomOptions roomOptions,
  });

  /// Starts delivering the events held since [connect] resolved.
  void releaseEvents();

  /// The server assigned room sid, once there is one.
  Future<String> getSid();

  /// Asks the server for a test scenario, by its livekit-client name
  /// ('signal-reconnect', 'full-reconnect', ...).
  Future<void> simulateScenario(String scenario);

  /// Leaves the room. The backend does not report this disconnect back.
  Future<void> disconnect();

  Future<void> dispose();

  // Local participant

  /// Publishes the media track of [track] and returns the server's
  /// [lk_models.TrackInfo]. The caller keeps owning capture, the backend must
  /// not stop the track.
  Future<lk_models.TrackInfo> publishTrack(
    LocalTrack track, {
    required String name,
    AudioPublishOptions? audioOptions,
    VideoPublishOptions? videoOptions,
  });

  /// Swaps the media track sent for [trackSid], after a restart or a camera
  /// switch replaced it.
  Future<void> replaceTrack(String trackSid, rtc.MediaStreamTrack track);

  Future<void> unpublishTrack(String trackSid);

  Future<void> setTrackMuted(String trackSid, bool muted);

  Future<void> publishData(
    List<int> data, {
    required bool reliable,
    List<String>? destinationIdentities,
    String? topic,
  });

  Future<void> setMetadata(String metadata);

  Future<void> setName(String name);

  Future<void> setAttributes(Map<String, String> attributes);

  // Remote participants

  void setSubscribed(String participantIdentity, String trackSid, bool subscribed);

  void updateTrackSettings(String participantIdentity, lk_rtc.UpdateTrackSettings settings);
}

/// What [RoomBackend.connect] returns, the backend's counterpart of the join
/// response.
@internal
class RoomBackendJoin {
  final lk_models.Room room;
  final lk_models.ParticipantInfo localParticipant;
  final List<lk_models.ParticipantInfo> otherParticipants;
  final String? serverVersion;
  final String? serverRegion;

  const RoomBackendJoin({
    required this.room,
    required this.localParticipant,
    required this.otherParticipants,
    this.serverVersion,
    this.serverRegion,
  });
}

/// The speaker state a backend reports, one entry per active speaker.
@internal
class RoomBackendSpeaker {
  final String sid;
  final double level;

  const RoomBackendSpeaker({required this.sid, required this.level});
}

/// How a backend reports to [Room]. The backend calls these one at a time and
/// awaits each, in the order the events happened.
@internal
abstract class RoomBackendDelegate {
  /// Participant snapshots, local or remote. Unknown remote identities are
  /// created.
  Future<void> onParticipantUpdates(List<lk_models.ParticipantInfo> infos);

  Future<void> onParticipantDisconnected(String identity);

  Future<void> onTrackSubscribed(
    String participantIdentity,
    String trackSid,
    rtc.MediaStreamTrack track,
    rtc.MediaStream stream,
  );

  Future<void> onTrackUnsubscribed(String participantIdentity, String trackSid);

  /// The full list of active speakers. Anyone missing stopped speaking.
  void onActiveSpeakers(List<RoomBackendSpeaker> speakers);

  void onRoomUpdate(lk_models.Room room);

  void onDataReceived(String participantIdentity, List<int> payload, String? topic);

  /// A signal only reconnect started, media keeps flowing.
  void onResuming();

  void onReconnecting();

  void onReconnected();

  /// The session ended without [RoomBackend.disconnect] being called.
  Future<void> onDisconnected(DisconnectReason reason);
}
