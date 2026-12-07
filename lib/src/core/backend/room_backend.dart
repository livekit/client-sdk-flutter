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

import '../../data_stream/data_streams.dart';
import '../../options.dart';
import '../../proto/livekit_models.pb.dart' as lk_models;
import '../../proto/livekit_rtc.pb.dart' as lk_rtc;
import '../../track/local/local.dart';
import '../../types/other.dart';
import '../../types/rpc.dart';
import 'room_backend_event.dart';

/// A transport that runs a room session for [Room] instead of the Dart
/// engine.
///
/// The Dart engine (signal client, peer connections, negotiation) is the
/// default on every platform. A backend replaces it with an implementation
/// that owns the session itself and reports state back through
/// [RoomBackendEvent]s. Room, participants and publications keep their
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
  /// How messages refer to this backend, for example
  /// 'the livekit-client web backend'.
  String get name;

  /// The optional features this backend implements. [Room.requireFeature]
  /// throws for the others.
  Set<RoomBackendFeature> get supportedFeatures;

  /// The data streams [Room] uses for its lifetime instead of its own. Set
  /// when [supportedFeatures] has [RoomBackendFeature.dataStreams].
  DataStreams? get dataStreams;

  /// Current state of the session.
  ConnectionState get connectionState;

  /// Warms up DNS and TLS for [url], as [Room.prepareConnection] does.
  Future<void> prepareConnection(String url, String? token);

  /// Connects and returns the join snapshot.
  ///
  /// The backend may report events while this runs. [Room] holds them until
  /// the snapshot is applied. A failed connect throws and reports no
  /// [SessionEnded].
  Future<RoomBackendJoin> connect(
    String url,
    String token, {
    required ConnectOptions connectOptions,
    required RoomOptions roomOptions,
  });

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
  Future<void> replaceTrack(TrackSid trackSid, rtc.MediaStreamTrack track);

  Future<void> unpublishTrack(TrackSid trackSid);

  Future<void> setTrackMuted(TrackSid trackSid, bool muted);

  Future<void> publishData(
    List<int> data, {
    required bool reliable,
    List<String>? destinationIdentities,
    String? topic,
  });

  Future<void> setMetadata(String metadata);

  Future<void> setName(String name);

  Future<void> setAttributes(Map<String, String> attributes);

  /// Sets who may subscribe to the local participant's tracks and sends it
  /// again after a reconnect. Only called when [supportedFeatures] has
  /// [RoomBackendFeature.trackSubscriptionPermissions].
  void setTrackSubscriptionPermissions({
    required bool allParticipantsAllowed,
    required List<ParticipantTrackPermission> trackPermissions,
  });

  // Remote participants

  void setSubscribed(ParticipantIdentity participantIdentity, TrackSid trackSid, bool subscribed);

  void updateTrackSettings(ParticipantIdentity participantIdentity, lk_rtc.UpdateTrackSettings settings);

  // End-to-end encryption, only called when [supportedFeatures] has
  // [RoomBackendFeature.e2ee]. The keys come from the BaseKeyProvider in the
  // room options passed to [connect].

  /// Turns encryption of the local participant's tracks on or off. A room
  /// connected with encryption starts with it on.
  Future<void> setE2EEEnabled(bool enabled);

  // RPC, only called when [supportedFeatures] has [RoomBackendFeature.rpc].
  // The backend answers requests itself, with the handlers registered here.

  /// Registers [handler] for requests to [method], for this and every later
  /// connection. Throws if [method] already has one.
  void registerRpcMethod(String method, RpcRequestHandler handler);

  void unregisterRpcMethod(String method);

  /// Calls [PerformRpcParams.method] on a remote participant. Throws an
  /// [RpcError] when the call fails.
  Future<String> performRpc(PerformRpcParams params);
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

/// Optional features a [RoomBackend] may not implement yet.
@internal
enum RoomBackendFeature {
  e2ee('End-to-end encryption'),
  rpc('RPC'),
  dataStreams('Data streams'),
  trackSubscriptionPermissions('Track subscription permissions');

  const RoomBackendFeature(this.label);

  /// The feature's name in messages.
  final String label;
}

/// A participant identity. A separate type, so it cannot be passed where a
/// sid is expected.
@internal
extension type const ParticipantIdentity(String value) implements String {}

/// A track sid. A separate type, so it cannot be passed where an identity is
/// expected.
@internal
extension type const TrackSid(String value) implements String {}
