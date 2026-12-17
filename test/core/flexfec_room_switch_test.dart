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

@Timeout(Duration(seconds: 10))
library;

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:mockito/mockito.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/mediastream_mock.dart';
import '../mock/peerconnection_mock.dart';

const _flexFec = 'video/flexfec-03';

/// The video receive codecs, in the order WebRTC reports them.
const _videoCodecs = [
  {'mimeType': 'video/VP8', 'clockRate': 90000},
  {'mimeType': 'video/rtx', 'clockRate': 90000},
  {'mimeType': 'video/H264', 'clockRate': 90000, 'sdpFmtpLine': 'profile-level-id=42e01f'},
  {'mimeType': 'video/flexfec-03', 'clockRate': 90000, 'sdpFmtpLine': 'repair-window=10000000'},
];

class _Receiver extends Mock implements rtc.RTCRtpReceiver {
  _Receiver(String kind) : track = FakeMediaStreamTrack(id: 'receiver-$kind', kind: kind);

  @override
  final rtc.MediaStreamTrack track;
}

/// A transceiver that records the codec preferences set on it.
class _Transceiver extends Mock implements rtc.RTCRtpTransceiver {
  _Transceiver(String kind, this.direction) : receiver = _Receiver(kind), sender = MockRtpSender(null);

  @override
  final rtc.RTCRtpReceiver receiver;

  @override
  final rtc.RTCRtpSender sender;

  final rtc.TransceiverDirection direction;

  /// Lowercase MIME types of the last codec preferences set, null if none were set.
  List<String>? codecPreferences;

  @override
  Future<rtc.TransceiverDirection> getDirection() async => direction;

  @override
  Future<void> setCodecPreferences(List<rtc.RTCRtpCodecCapability> codecs) async {
    codecPreferences = codecs.map((c) => c.mimeType.toLowerCase()).toList();
  }
}

/// A peer connection with the transceivers a subscriber has after the server's offer, which records the transceivers
/// added to it.
class _RecordingPeerConnection extends MockPeerConnection {
  static final created = <_RecordingPeerConnection>[];

  static Future<rtc.RTCPeerConnection> create(
    Map<String, dynamic> configuration, [
    Map<String, dynamic>? constraints,
  ]) async => _RecordingPeerConnection();

  _RecordingPeerConnection() {
    created.add(this);
  }

  /// What an offer of a video and an audio track creates on the answerer, plus a video sender.
  final existing = [
    _Transceiver('video', rtc.TransceiverDirection.RecvOnly),
    _Transceiver('audio', rtc.TransceiverDirection.RecvOnly),
    _Transceiver('video', rtc.TransceiverDirection.SendOnly),
  ];

  final added = <(rtc.RTCRtpMediaType?, _Transceiver)>[];

  @override
  Future<List<rtc.RTCRtpTransceiver>> getTransceivers() async => [...existing, ...added.map((a) => a.$2)];

  @override
  Future<rtc.RTCRtpTransceiver> addTransceiver({
    rtc.MediaStreamTrack? track,
    rtc.RTCRtpMediaType? kind,
    rtc.RTCRtpTransceiverInit? init,
  }) async {
    final transceiver = _Transceiver(
      kind == rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio ? 'audio' : 'video',
      init?.direction ?? rtc.TransceiverDirection.SendRecv,
    );
    added.add((kind, transceiver));
    return transceiver;
  }
}

lk_models.TrackInfo _videoTrackInfo(String sid) => lk_models.TrackInfo(
  sid: sid,
  name: 'video-$sid',
  type: lk_models.TrackType.VIDEO,
  source: lk_models.TrackSource.CAMERA,
);

lk_models.TrackInfo _audioTrackInfo(String sid) => lk_models.TrackInfo(
  sid: sid,
  name: 'audio-$sid',
  type: lk_models.TrackType.AUDIO,
  source: lk_models.TrackSource.MICROPHONE,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const webrtcChannel = MethodChannel('FlutterWebRTC.Method');

  group('RoomOptions.enableFlexFec', () {
    test('is enabled by default and kept by copyWith', () {
      expect(const RoomOptions().enableFlexFec, isTrue);
      expect(const RoomOptions().copyWith(adaptiveStream: true).enableFlexFec, isTrue);
      expect(const RoomOptions().copyWith(enableFlexFec: false).enableFlexFec, isFalse);
      expect(const RoomOptions(enableFlexFec: false).copyWith(dynacast: true).enableFlexFec, isFalse);
    });
  });

  group('subscriber FEC protection', () {
    late E2EContainer container;
    late Room room;

    setUp(() {
      resetMockDataChannels();
    });

    tearDown(() async {
      await container.dispose();
    });

    Future<void> connect({RoomOptions roomOptions = const RoomOptions()}) async {
      container = E2EContainer(roomOptions: roomOptions);
      room = container.room;
      await container.connectRoom();
    }

    /// Publishes [tracks] as the remote participant `bob`.
    Future<RemoteParticipant> publishRemote(List<lk_models.TrackInfo> tracks) async {
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          update: lk_rtc.ParticipantUpdate(
            participants: [
              lk_models.ParticipantInfo(
                sid: 'bob_sid',
                identity: 'bob',
                state: lk_models.ParticipantInfo_State.ACTIVE,
                tracks: tracks,
              ),
            ],
          ),
        ).writeToBuffer(),
      );
      for (var i = 0; i < 100 && room.remoteParticipants['bob']?.trackPublications.length != tracks.length; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final participant = room.remoteParticipants['bob'];
      expect(participant?.trackPublications, hasLength(tracks.length));
      return participant!;
    }

    lk_rtc.UpdateTrackSettings? lastSettingsFor(String sid) => container.wsConnector.sentData
        .map(lk_rtc.SignalRequest.fromBuffer)
        .where((r) => r.hasTrackSetting() && r.trackSetting.trackSids.contains(sid))
        .lastOrNull
        ?.trackSetting;

    Future<void> subscribe(RemoteTrackPublication pub) async {
      final stream = FakeMediaStream('stream-${pub.sid}');
      final track = FakeMediaStreamTrack(id: pub.sid, kind: 'video');
      await stream.addTrack(track);
      await pub.updateTrack(RemoteVideoTrack(TrackSource.camera, stream, track));
    }

    test('requests adaptive protection for every subscribed video track by default', () async {
      await connect();
      final bob = await publishRemote([_videoTrackInfo('TR_video'), _audioTrackInfo('TR_audio')]);
      final video = bob.trackPublications['TR_video']!;
      final audio = bob.trackPublications['TR_audio']!;

      expect(video.fecProtection, FecProtection.adaptive);
      expect(audio.fecProtection, FecProtection.disabled);
      expect(lastSettingsFor('TR_video'), isNull, reason: 'nothing is sent before the track is subscribed');

      await subscribe(video);
      final settings = lastSettingsFor('TR_video');
      expect(settings, isNotNull, reason: 'the subscription should send the default protection');
      expect(settings!.fec.mode, lk_rtc.FECProtectionMode.FEC_MODE_ADAPTIVE);
    });

    test('switches the protection of a single track at any time', () async {
      await connect();
      final bob = await publishRemote([_videoTrackInfo('TR_a'), _videoTrackInfo('TR_b')]);
      final a = bob.trackPublications['TR_a']!;
      final b = bob.trackPublications['TR_b']!;
      await subscribe(a);
      await subscribe(b);

      await a.setFecProtection(const FecProtection.fixed(FecProtectionLevel.high));
      expect(lastSettingsFor('TR_a')!.fec.mode, lk_rtc.FECProtectionMode.FEC_MODE_FIXED);
      expect(lastSettingsFor('TR_a')!.fec.level, lk_rtc.FECProtectionLevel.FEC_LEVEL_HIGH);

      await a.setFecProtection(FecProtection.disabled);
      expect(lastSettingsFor('TR_a')!.fec.mode, lk_rtc.FECProtectionMode.FEC_MODE_DISABLED);

      await a.setFecProtection(const FecProtection.minimum(FecProtectionLevel.medium));
      expect(lastSettingsFor('TR_a')!.fec.mode, lk_rtc.FECProtectionMode.FEC_MODE_MINIMUM);
      expect(lastSettingsFor('TR_a')!.fec.level, lk_rtc.FECProtectionLevel.FEC_LEVEL_MEDIUM);

      expect(b.fecProtection, FecProtection.adaptive, reason: 'the other track keeps its own protection');
      expect(lastSettingsFor('TR_b')!.fec.mode, lk_rtc.FECProtectionMode.FEC_MODE_ADAPTIVE);
    });

    test('requests nothing and ignores setFecProtection when disabled in the room options', () async {
      await connect(roomOptions: const RoomOptions(enableFlexFec: false));
      final bob = await publishRemote([_videoTrackInfo('TR_video')]);
      final video = bob.trackPublications['TR_video']!;
      expect(video.fecProtection, FecProtection.disabled);

      await subscribe(video);
      await video.setFecProtection(const FecProtection.fixed(FecProtectionLevel.high));

      expect(video.fecProtection, FecProtection.disabled);
      final settings = lastSettingsFor('TR_video');
      expect(settings?.hasFec() ?? false, isFalse, reason: 'no FEC request may reach the server');
    });

    test('restores the requested protection after a full reconnect', () async {
      await connect();
      var bob = await publishRemote([_videoTrackInfo('TR_switched'), _videoTrackInfo('TR_default')]);
      await bob.trackPublications['TR_switched']!.setFecProtection(const FecProtection.fixed(FecProtectionLevel.low));

      final previousHandlers = container.wsConnector.handlers;
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          leave: lk_rtc.LeaveRequest(
            action: lk_rtc.LeaveRequest_Action.RECONNECT,
            reason: lk_models.DisconnectReason.SERVER_SHUTDOWN,
          ),
        ).writeToBuffer(),
      );
      for (var i = 0; i < 200 && identical(container.wsConnector.handlers, previousHandlers); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await container.answerJoin();
      await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
      expect(room.remoteParticipants, isEmpty, reason: 'a full reconnect drops the remote participants');

      bob = await publishRemote([_videoTrackInfo('TR_switched'), _videoTrackInfo('TR_default')]);
      final switched = bob.trackPublications['TR_switched']!;
      expect(switched.fecProtection, const FecProtection.fixed(FecProtectionLevel.low));
      expect(bob.trackPublications['TR_default']!.fecProtection, FecProtection.adaptive);

      container.wsConnector.sentData.clear();
      await subscribe(switched);
      expect(lastSettingsFor('TR_switched')!.fec.mode, lk_rtc.FECProtectionMode.FEC_MODE_FIXED);
    });

    test('does not restore a protection after the room disconnects', () async {
      await connect();
      final bob = await publishRemote([_videoTrackInfo('TR_video')]);
      await bob.trackPublications['TR_video']!.setFecProtection(FecProtection.disabled);

      await room.disconnect();
      resetMockDataChannels();
      await container.connectRoom();

      final again = await publishRemote([_videoTrackInfo('TR_video')]);
      expect(again.trackPublications['TR_video']!.fecProtection, FecProtection.adaptive);
    });
  });

  group('receive-side negotiation', () {
    late E2EContainer container;

    setUp(() {
      resetMockDataChannels();
      _RecordingPeerConnection.created.clear();
      messenger.setMockMethodCallHandler(webrtcChannel, (call) async {
        if (call.method == 'getRtpReceiverCapabilities') {
          return <String, dynamic>{
            'codecs': (call.arguments as Map)['kind'] == 'video' ? _videoCodecs : <dynamic>[],
            'headerExtensions': <dynamic>[],
            'fecMechanisms': <dynamic>[],
          };
        }
        return null;
      });
    });

    tearDown(() async {
      await container.dispose();
      messenger.setMockMethodCallHandler(webrtcChannel, null);
    });

    Future<void> connect({required bool enableFlexFec, required bool singlePeerConnection}) async {
      container = E2EContainer(
        roomOptions: RoomOptions(enableFlexFec: enableFlexFec),
        peerConnectionCreate: _RecordingPeerConnection.create,
      );
      await container.connectRoom(singlePeerConnection: singlePeerConnection);
    }

    _RecordingPeerConnection pcOf(dynamic transport) => transport.pc as _RecordingPeerConnection;

    test('excludes FlexFEC from the subscriber video receivers when disabled', () async {
      await connect(enableFlexFec: false, singlePeerConnection: false);
      final subscriber = pcOf(container.engine.subscriber);
      final [videoReceiver, audioReceiver, videoSender] = subscriber.existing;

      expect(videoReceiver.codecPreferences, ['video/vp8', 'video/rtx', 'video/h264']);
      expect(audioReceiver.codecPreferences, isNull);
      expect(videoSender.codecPreferences, isNull);
    });

    test('leaves the subscriber video receivers alone when enabled', () async {
      await connect(enableFlexFec: true, singlePeerConnection: false);
      final subscriber = pcOf(container.engine.subscriber);

      expect(subscriber.existing.map((t) => t.codecPreferences), everyElement(isNull));
    });

    Future<List<(rtc.RTCRtpMediaType?, _Transceiver)>> requireMediaSections() async {
      final publisher = pcOf(container.engine.publisher);
      final before = publisher.added.length;
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          mediaSectionsRequirement: lk_rtc.MediaSectionsRequirement(numAudios: 1, numVideos: 2),
        ).writeToBuffer(),
      );
      for (var i = 0; i < 100 && publisher.added.length < before + 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // Let the preferences be applied to the last transceiver added.
      await Future<void>.delayed(const Duration(milliseconds: 10));
      return publisher.added.sublist(before);
    }

    test('excludes FlexFEC from the receivers a single peer connection adds when disabled', () async {
      await connect(enableFlexFec: false, singlePeerConnection: true);
      final added = await requireMediaSections();

      expect(added, hasLength(3));
      for (final (kind, transceiver) in added) {
        if (kind == rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo) {
          expect(transceiver.codecPreferences, isNot(contains(_flexFec)));
          expect(transceiver.codecPreferences, contains('video/vp8'));
        } else {
          expect(transceiver.codecPreferences, isNull);
        }
      }
    });

    test('leaves the receivers a single peer connection adds alone when enabled', () async {
      await connect(enableFlexFec: true, singlePeerConnection: true);
      final added = await requireMediaSections();

      expect(added, hasLength(3));
      expect(added.map((a) => a.$2.codecPreferences), everyElement(isNull));
    });
  });
}
