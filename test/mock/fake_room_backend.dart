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

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/backend/room_backend.dart';
import 'package:livekit_client/src/core/backend/room_backend_event.dart';
import 'package:livekit_client/src/data_stream/data_streams.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'test_data.dart';

/// A [RoomBackend] driven by the test: [emit] reports events, [calls] records
/// what Room asked for.
class FakeRoomBackend implements RoomBackend {
  FakeRoomBackend(this._sink);

  final RoomBackendSink _sink;

  /// What Room called, in order, as short strings.
  final List<String> calls = [];

  RoomBackendJoin join = RoomBackendJoin(
    room: lk_models.Room(name: 'room_name', sid: 'RM_fake', metadata: 'initial'),
    localParticipant: localParticipantData,
    otherParticipants: [],
    serverVersion: '1.9.0',
  );

  /// Runs inside [connect], before it returns or throws.
  void Function()? duringConnect;

  /// Thrown by [connect] when set.
  Object? connectError;

  /// The room options of the last [connect].
  RoomOptions? connectedRoomOptions;

  /// The RPC handlers Room registered.
  final Map<String, RpcRequestHandler> rpcHandlers = {};

  /// Answers [performRpc].
  Future<String> Function(PerformRpcParams params) onPerformRpc = (_) async =>
      throw RpcError.builtIn(RpcError.recipientNotFound);

  void emit(RoomBackendEvent event) => _sink(event);

  @override
  String get name => 'the fake backend';

  @override
  DataStreams? dataStreams;

  @override
  Set<RoomBackendFeature> supportedFeatures = {};

  @override
  ConnectionState connectionState = ConnectionState.disconnected;

  @override
  Future<void> prepareConnection(String url, String? token) async => calls.add('prepareConnection');

  @override
  Future<RoomBackendJoin> connect(
    String url,
    String token, {
    required ConnectOptions connectOptions,
    required RoomOptions roomOptions,
  }) async {
    calls.add('connect');
    connectedRoomOptions = roomOptions;
    connectionState = ConnectionState.connecting;
    duringConnect?.call();
    if (connectError case final error?) {
      connectionState = ConnectionState.disconnected;
      throw error;
    }
    connectionState = ConnectionState.connected;
    return join;
  }

  @override
  Future<String> getSid() async => join.room.sid;

  @override
  Future<void> simulateScenario(String scenario) async => calls.add('simulateScenario $scenario');

  @override
  Future<void> disconnect() async {
    calls.add('disconnect');
    connectionState = ConnectionState.disconnected;
  }

  @override
  Future<void> dispose() async => calls.add('dispose');

  @override
  Future<lk_models.TrackInfo> publishTrack(
    LocalTrack track, {
    required String name,
    AudioPublishOptions? audioOptions,
    VideoPublishOptions? videoOptions,
  }) async {
    calls.add('publishTrack $name');
    return localAudioTrack;
  }

  @override
  Future<void> replaceTrack(TrackSid trackSid, rtc.MediaStreamTrack track) async => calls.add('replaceTrack $trackSid');

  @override
  Future<void> unpublishTrack(TrackSid trackSid) async => calls.add('unpublishTrack $trackSid');

  @override
  Future<void> setTrackMuted(TrackSid trackSid, bool muted) async => calls.add('setTrackMuted $trackSid $muted');

  @override
  Future<void> publishData(
    List<int> data, {
    required bool reliable,
    List<String>? destinationIdentities,
    String? topic,
  }) async => calls.add('publishData ${data.length} reliable=$reliable topic=$topic');

  @override
  Future<void> setMetadata(String metadata) async => calls.add('setMetadata $metadata');

  @override
  Future<void> setName(String name) async => calls.add('setName $name');

  @override
  Future<void> setAttributes(Map<String, String> attributes) async => calls.add('setAttributes $attributes');

  @override
  void setTrackSubscriptionPermissions({
    required bool allParticipantsAllowed,
    required List<ParticipantTrackPermission> trackPermissions,
  }) => calls.add(
    'setTrackSubscriptionPermissions $allParticipantsAllowed ${trackPermissions.map((p) => p.participantIdentity)}',
  );

  @override
  void setSubscribed(ParticipantIdentity participantIdentity, TrackSid trackSid, bool subscribed) =>
      calls.add('setSubscribed $participantIdentity $trackSid $subscribed');

  @override
  void updateTrackSettings(ParticipantIdentity participantIdentity, lk_rtc.UpdateTrackSettings settings) =>
      calls.add('updateTrackSettings $participantIdentity ${settings.trackSids}');

  @override
  Future<void> setE2EEEnabled(bool enabled) async => calls.add('setE2EEEnabled $enabled');

  @override
  void registerRpcMethod(String method, RpcRequestHandler handler) {
    calls.add('registerRpcMethod $method');
    rpcHandlers[method] = handler;
  }

  @override
  void unregisterRpcMethod(String method) {
    calls.add('unregisterRpcMethod $method');
    rpcHandlers.remove(method);
  }

  @override
  Future<String> performRpc(PerformRpcParams params) {
    calls.add('performRpc ${params.destinationIdentity} ${params.method}');
    return onPerformRpc(params);
  }
}
