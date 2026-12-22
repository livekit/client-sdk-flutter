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

@Timeout(Duration(seconds: 5))
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/backend/backend.dart';
import 'package:livekit_client/src/core/backend/room_backend.dart';
import 'package:livekit_client/src/core/backend/room_backend_event.dart';
import 'package:livekit_client/src/data_stream/data_streams.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import '../../mock/fake_room_backend.dart';
import '../../mock/mediastream_mock.dart';
import '../../mock/test_data.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeRoomBackend backend;
  late Room room;
  late List<RoomEvent> seen;

  setUp(() {
    debugRoomBackendFactory = (sink) => backend = FakeRoomBackend(sink);
    room = Room();
    seen = [];
    room.events.listen(seen.add);
  });

  tearDown(() async {
    await room.dispose();
    debugRoomBackendFactory = null;
  });

  Future<void> settle() => pumpEventQueue();

  group('connect', () {
    test('applies the join snapshot', () async {
      backend.join = RoomBackendJoin(
        room: lk_models.Room(name: 'room_name', sid: 'RM_fake', metadata: 'initial'),
        localParticipant: localParticipantData,
        otherParticipants: [remoteParticipantData],
      );
      await room.connect('ws://example', 'token');

      expect(room.connectionState, ConnectionState.connected);
      expect(room.name, 'room_name');
      expect(room.metadata, 'initial');
      expect(room.localParticipant?.identity, localParticipantData.identity);
      expect(room.remoteParticipants.keys, [remoteParticipantData.identity]);
      expect(await room.getSid(), 'RM_fake');
    });

    test('delivers events reported while connecting after RoomConnectedEvent', () async {
      backend.duringConnect = () => backend.emit(ParticipantInfoChanged(remoteParticipantData));
      await room.connect('ws://example', 'token');
      await settle();

      final connected = seen.indexWhere((e) => e is RoomConnectedEvent);
      final joined = seen.indexWhere((e) => e is ParticipantConnectedEvent);
      expect(connected, isNonNegative);
      expect(joined, greaterThan(connected));
      expect(room.remoteParticipants.keys, [remoteParticipantData.identity]);
    });

    test('a failed connect emits no RoomDisconnectedEvent', () async {
      backend.duringConnect = () => backend.emit(const SessionEnded(DisconnectReason.unknown));
      backend.connectError = ConnectException('invalid API key', reason: ConnectionErrorReason.NotAllowed);

      await expectLater(room.connect('ws://example', 'token'), throwsA(isA<ConnectException>()));
      await settle();

      expect(seen.whereType<RoomDisconnectedEvent>(), isEmpty);
      expect(room.connectionState, ConnectionState.disconnected);
    });
  });

  group('events', () {
    setUp(() => room.connect('ws://example', 'token'));

    test('participants join and leave', () async {
      backend.emit(ParticipantInfoChanged(remoteParticipantData));
      await settle();
      expect(seen.whereType<ParticipantConnectedEvent>().single.participant.identity, remoteParticipantData.identity);

      backend.emit(ParticipantLeft(ParticipantIdentity(remoteParticipantData.identity)));
      await settle();
      expect(seen.whereType<ParticipantDisconnectedEvent>(), hasLength(1));
      expect(room.remoteParticipants, isEmpty);
    });

    test('participants that leave during a reconnect are reported', () async {
      backend.emit(ParticipantInfoChanged(remoteParticipantData));
      // livekit-client reports remote participants as gone when a full
      // reconnect starts, after the room is already reconnecting.
      backend.connectionState = ConnectionState.reconnecting;
      backend.emit(const SessionReconnecting());
      backend.emit(ParticipantLeft(ParticipantIdentity(remoteParticipantData.identity)));
      await settle();

      expect(
        seen.whereType<ParticipantDisconnectedEvent>().single.participant.identity,
        remoteParticipantData.identity,
      );
      expect(room.remoteParticipants, isEmpty);
    });

    test('the local participant follows the info of a new session', () async {
      backend.emit(ParticipantInfoChanged(localParticipantData.deepCopy()..sid = 'PA_new_session'));
      await settle();

      expect(room.localParticipant!.sid, 'PA_new_session');
      expect(room.remoteParticipants, isEmpty);
    });

    test('room info changes', () async {
      backend.emit(RoomInfoChanged(lk_models.Room(name: 'room_name', sid: 'RM_fake', metadata: 'changed')));
      await settle();
      expect(seen.whereType<RoomMetadataChangedEvent>().single.metadata, 'changed');
      expect(room.metadata, 'changed');
    });

    test('data packets', () async {
      backend.emit(ParticipantInfoChanged(remoteParticipantData));
      backend.emit(
        DataPacketReceived(
          participantIdentity: ParticipantIdentity(remoteParticipantData.identity),
          payload: [1, 2, 3],
          topic: 'chat',
        ),
      );
      await settle();
      final event = seen.whereType<DataReceivedEvent>().single;
      expect(event.participant?.identity, remoteParticipantData.identity);
      expect(event.data, [1, 2, 3]);
      expect(event.topic, 'chat');
    });

    test('reconnect events', () async {
      backend.emit(const SessionResuming());
      backend.emit(const SessionReconnecting());
      backend.emit(const SessionReconnected());
      await settle();
      expect(seen.whereType<RoomResumingEvent>(), hasLength(1));
      expect(seen.whereType<RoomReconnectingEvent>(), hasLength(1));
      expect(seen.whereType<RoomReconnectedEvent>(), hasLength(1));
    });

    test('a session the server ended is reported once, later events are dropped', () async {
      backend.emit(const SessionEnded(DisconnectReason.serverShutdown));
      backend.emit(ParticipantInfoChanged(remoteParticipantData));
      await settle();

      expect(seen.whereType<RoomDisconnectedEvent>().single.reason, DisconnectReason.serverShutdown);
      expect(room.remoteParticipants, isEmpty);
      expect(room.localParticipant, isNull);
    });

    test('a disconnect() while a server-ended session is cleaned up adds no second event', () async {
      final participant = room.localParticipant!;
      await participant.publishAudioTrack(
        LocalAudioTrack(
          TrackSource.microphone,
          FakeMediaStream('stream-1'),
          FakeMediaStreamTrack(id: 'audio-1', kind: 'audio'),
          const AudioCaptureOptions(),
        ),
      );
      // The cleanup unpublishes the track, and the app leaves from that event.
      room.events.on<LocalTrackUnpublishedEvent>((_) => room.disconnect());

      backend.connectionState = ConnectionState.disconnected;
      backend.emit(const SessionEnded(DisconnectReason.serverShutdown));
      await settle();

      expect(seen.whereType<RoomDisconnectedEvent>().map((e) => e.reason), [DisconnectReason.serverShutdown]);
    });

    test('events that arrive while the room is disposed are dropped', () async {
      final disposed = room.dispose();
      backend.emit(ParticipantInfoChanged(remoteParticipantData));
      await disposed;
      await settle();

      expect(room.remoteParticipants, isEmpty);
      expect(seen.whereType<ParticipantConnectedEvent>(), isEmpty);
    });

    test('events after disconnect() are dropped', () async {
      await room.disconnect();
      backend.emit(ParticipantInfoChanged(remoteParticipantData));
      await settle();

      expect(backend.calls, contains('disconnect'));
      expect(seen.whereType<RoomDisconnectedEvent>().single.reason, DisconnectReason.clientInitiated);
      expect(room.remoteParticipants, isEmpty);
    });
  });

  group('encryption', () {
    late BaseKeyProvider keyProvider;

    setUp(() async {
      backend.supportedFeatures = {RoomBackendFeature.e2ee};
      keyProvider = BaseKeyProvider.forBackend(
        rtc.KeyProviderOptions(
          sharedKey: true,
          ratchetSalt: Uint8List.fromList(defaultRatchetSalt.codeUnits),
          ratchetWindowSize: defaultRatchetWindowSize,
          failureTolerance: defaultFailureTolerance,
          keyRingSize: defaultKeyRingSize,
        ),
      );
      await room.connect(
        'ws://example',
        'token',
        // ignore: deprecated_member_use_from_same_package
        roomOptions: RoomOptions(encryption: E2EEOptions(keyProvider: keyProvider)),
      );
    });

    test('the backend gets the encryption options without a backup codec', () {
      final options = backend.connectedRoomOptions!;
      expect(options.encryption?.keyProvider, same(keyProvider));
      expect(options.defaultVideoPublishOptions.backupVideoCodec.enabled, isFalse);
      expect(room.e2eeManager?.keyProvider, same(keyProvider));
      expect(room.e2eeManager?.isDataChannelEncryptionEnabled, isTrue);
    });

    test('turning encryption off goes to the backend', () async {
      await room.setE2EEEnabled(false);
      expect(backend.calls, contains('setE2EEEnabled false'));
    });

    test("a participant's encryption state is reported for each publication", () async {
      backend.emit(ParticipantInfoChanged(remoteParticipantData));
      await settle();
      final participant = room.remoteParticipants.values.single;
      expect(participant.trackPublications, isNotEmpty);

      backend.emit(
        EncryptionStateChanged(
          participantIdentity: ParticipantIdentity(remoteParticipantData.identity),
          state: E2EEState.kMissingKey,
        ),
      );
      await settle();

      final reported = seen.whereType<TrackE2EEStateEvent>().toList();
      expect(reported.map((e) => e.publication.sid), participant.trackPublications.keys);
      expect(reported.map((e) => e.state).toSet(), {E2EEState.kMissingKey});
    });

    test('a publication added later gets the last reported state', () async {
      backend.emit(
        EncryptionStateChanged(
          participantIdentity: ParticipantIdentity(room.localParticipant!.identity),
          state: E2EEState.kOk,
        ),
      );
      await settle();
      expect(seen.whereType<TrackE2EEStateEvent>(), isEmpty);

      await room.localParticipant!.publishAudioTrack(
        LocalAudioTrack(
          TrackSource.microphone,
          FakeMediaStream('stream-1'),
          FakeMediaStreamTrack(id: 'audio-1', kind: 'audio'),
          const AudioCaptureOptions(),
        ),
      );
      await settle();
      final reported = seen.whereType<TrackE2EEStateEvent>().single;
      expect(reported.publication.sid, localAudioTrack.sid);
      expect(reported.state, E2EEState.kOk);
    });

    test('a room without encryption has no E2EE manager', () async {
      await room.disconnect();
      await room.connect('ws://example', 'token', roomOptions: const RoomOptions());
      expect(room.e2eeManager, isNull);
    });
  });

  group('commands', () {
    setUp(() => room.connect('ws://example', 'token'));

    test('local participant changes go to the backend', () async {
      final participant = room.localParticipant!;
      await participant.setMetadata('meta');
      await participant.setName('name');
      await participant.setAttributes({'k': 'v'});
      await participant.publishData([1, 2], reliable: false, topic: 't');

      expect(backend.calls, containsAllInOrder(['setMetadata meta', 'setName name', 'setAttributes {k: v}']));
      expect(backend.calls, contains('publishData 2 reliable=false topic=t'));
    });

    test('a track republished under a new sid gets a new publication', () async {
      final participant = room.localParticipant!;
      final track = LocalAudioTrack(
        TrackSource.microphone,
        FakeMediaStream('stream-1'),
        FakeMediaStreamTrack(id: 'audio-1', kind: 'audio'),
        const AudioCaptureOptions(),
      );
      await participant.publishAudioTrack(track);
      expect(participant.trackPublications.keys, [localAudioTrack.sid]);

      final republished = lk_models.TrackInfo(sid: 'TR_republished', type: lk_models.TrackType.AUDIO);
      backend.emit(LocalTrackRepublished(previousSid: TrackSid(localAudioTrack.sid), info: republished));
      await settle();

      expect(participant.trackPublications.keys, ['TR_republished']);
      expect(participant.trackPublications['TR_republished']!.track, same(track));
      expect(seen.whereType<LocalTrackPublishedEvent>().map((e) => e.publication.sid), [
        localAudioTrack.sid,
        'TR_republished',
      ]);

      // A restarted media track is sent for the new sid.
      await track.backendReplaceTrack!(FakeMediaStreamTrack(id: 'audio-2', kind: 'audio'));
      expect(backend.calls, contains('replaceTrack TR_republished'));

      // Only the new publication follows the track's mute updates.
      await track.mute(stopOnMute: false);
      await settle();
      expect(seen.whereType<TrackMutedEvent>().map((e) => e.publication.sid), ['TR_republished']);
      expect(backend.calls.where((c) => c.startsWith('setTrackMuted')), ['setTrackMuted TR_republished true']);

      // An ended track removes the publication that holds it now.
      track.events.emit(TrackEndedEvent(track: track));
      await settle();
      expect(participant.trackPublications, isEmpty);
      expect(backend.calls, contains('unpublishTrack TR_republished'));
    });

    test('simulated scenarios map to livekit-client names', () async {
      await room.sendSimulateScenario(signalReconnect: true);
      expect(backend.calls, contains('simulateScenario signal-reconnect'));
    });

    test('features the backend lacks throw UnsupportedError', () {
      expect(() => room.registerRpcMethod('m', (_) async => ''), throwsUnsupportedError);
      expect(() => room.localParticipant!.sendText('hi'), throwsUnsupportedError);
      expect(() => room.localParticipant!.sendBytes([1]), throwsUnsupportedError);
    });

    test('a publisher denying the subscription is reported', () async {
      backend.emit(ParticipantInfoChanged(remoteParticipantData));
      await settle();
      final participant = room.remoteParticipants.values.single;
      final publication = participant.trackPublications.values.first;

      backend.emit(
        RemoteTrackSubscriptionAllowedChanged(
          participantIdentity: ParticipantIdentity(participant.identity),
          trackSid: TrackSid(publication.sid),
          allowed: false,
        ),
      );
      await settle();
      final event = seen.whereType<TrackSubscriptionPermissionChangedEvent>().single;
      expect(event.publication, same(publication));
      expect(event.state, TrackSubscriptionState.notAllowed);
    });

    test('track subscription permissions go to the backend', () {
      backend.supportedFeatures = {RoomBackendFeature.trackSubscriptionPermissions};
      room.localParticipant!.setTrackSubscriptionPermissions(
        allParticipantsAllowed: false,
        trackPermissions: [const ParticipantTrackPermission('bob', true, null)],
      );
      expect(backend.calls, contains('setTrackSubscriptionPermissions false (bob)'));
    });

    test('features the backend supports do not throw', () {
      backend.supportedFeatures = {RoomBackendFeature.rpc};
      room.registerRpcMethod('m', (_) async => '');
      expect(room.supportsFeature(RoomBackendFeature.dataStreams), isFalse);
    });
  });

  group('rpc', () {
    late Room rpcRoom;

    setUp(() async {
      debugRoomBackendFactory = (sink) => backend = FakeRoomBackend(sink)..supportedFeatures = {RoomBackendFeature.rpc};
      rpcRoom = Room();
      await rpcRoom.connect('ws://example', 'token');
    });

    tearDown(() => rpcRoom.dispose());

    test('the backend answers requests with the registered handlers', () async {
      rpcRoom.registerRpcMethod('greet', (data) async => 'hi ${data.callerIdentity}');
      expect(backend.calls, contains('registerRpcMethod greet'));
      final response = await backend.rpcHandlers['greet']!(
        RpcInvocationData(requestId: 'r1', callerIdentity: 'bob', payload: '', responseTimeoutMs: 8000),
      );
      expect(response, 'hi bob');
      // Room does not take requests over data streams itself.
      expect(rpcRoom.dataStreams.textStreamHandlers.keys, isNot(contains(kRpcRequestTopic)));

      expect(() => rpcRoom.registerRpcMethod('greet', (_) async => ''), throwsException);
      rpcRoom.unregisterRpcMethod('greet');
      expect(backend.rpcHandlers, isEmpty);
    });

    test('calls go to the backend and its errors reach the caller', () async {
      backend.onPerformRpc = (params) async => 'echo ${params.payload}';
      final params = PerformRpcParams(destinationIdentity: 'bob', method: 'echo', payload: 'x');
      expect(await rpcRoom.localParticipant!.performRpc(params), 'echo x');
      expect(backend.calls, contains('performRpc bob echo'));

      backend.onPerformRpc = (_) async => throw RpcError(code: 2001, message: 'nope', data: 'd');
      await expectLater(
        rpcRoom.localParticipant!.performRpc(params),
        throwsA(isA<RpcError>().having((e) => e.code, 'code', 2001).having((e) => e.data, 'data', 'd')),
      );
    });
  });

  test('a backend with data streams replaces the room\'s own', () async {
    final streams = _RecordingDataStreams();
    debugRoomBackendFactory = (sink) => backend = FakeRoomBackend(sink)
      ..supportedFeatures = {RoomBackendFeature.rpc, RoomBackendFeature.dataStreams}
      ..dataStreams = streams;
    final streamsRoom = Room();
    addTearDown(streamsRoom.dispose);
    expect(streamsRoom.dataStreams, same(streams));

    streamsRoom.registerTextStreamHandler('chat', (_, _) {});
    await streamsRoom.connect('ws://example', 'token');
    await streamsRoom.localParticipant!.sendText('hi', options: SendTextOptions(topic: 'chat'));
    expect(streams.calls, ['registerTextStreamHandler chat', 'sendText chat']);
  });
}

/// Records the calls Room makes, only the ones the test needs.
class _RecordingDataStreams implements DataStreams {
  final List<String> calls = [];
  final Map<String, TextStreamHandler> _textStreamHandlers = {};

  @override
  Map<String, TextStreamHandler> get textStreamHandlers => _textStreamHandlers;

  @override
  void registerTextStreamHandler(String topic, TextStreamHandler callback) {
    calls.add('registerTextStreamHandler $topic');
    _textStreamHandlers[topic] = callback;
  }

  @override
  Future<TextStreamInfo> sendText(String text, SendTextOptions? options) async {
    calls.add('sendText ${options?.topic}');
    return TextStreamInfo(
      id: 'id',
      mimeType: 'text/plain',
      topic: options?.topic ?? '',
      timestamp: 0,
      size: text.length,
      sendingParticipantIdentity: '',
    );
  }

  @override
  Future<void> reset() async {}

  @override
  Future<void> dispose() async {}

  @override
  Future<void> closeStreamsFrom(String identity) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
