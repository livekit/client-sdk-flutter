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

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/transport.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import '../mock/e2e_container.dart';
import '../mock/mediastream_mock.dart';
import '../mock/peerconnection_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Transport stops removed transceivers', () {
    late Transport transport;
    late MockPeerConnection pc;

    setUp(() async {
      transport = await Transport.create(MockPeerConnection.create, connectOptions: const ConnectOptions());
      pc = transport.pc as MockPeerConnection;
      transport.onOffer = (_, _) {};
    });

    tearDown(() async {
      await transport.dispose();
    });

    Future<MockRtpTransceiver> add(String kind, {rtc.TransceiverDirection? direction, bool negotiated = true}) async {
      final transceiver =
          await pc.addTransceiver(
                kind: kind == 'audio'
                    ? rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio
                    : rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo,
                init: rtc.RTCRtpTransceiverInit(direction: direction ?? rtc.TransceiverDirection.SendOnly),
              )
              as MockRtpTransceiver;
      if (negotiated) transceiver.state.mid = transceiver.sender.senderId;
      return transceiver;
    }

    bool isStopped(MockRtpTransceiver t) => t.state.direction == rtc.TransceiverDirection.Stopped;

    Future<void> stop(List<MockRtpTransceiver> removed) async {
      transport.stopTransceiversBeforeNextOffer(removed);
      await transport.createAndSendOffer();
    }

    test('stops a removed transceiver while another of its kind is live', () async {
      final removed = await add('video');
      final other = await add('video');

      await stop([removed]);

      expect(isStopped(removed), isTrue);
      expect(isStopped(other), isFalse);
    });

    test('keeps the last live transceiver of each kind', () async {
      final audio = await add('audio');
      final video = await add('video');
      final secondVideo = await add('video');

      await stop([audio, video, secondVideo]);

      // video goes, then secondVideo is the last live video and stays, as audio does
      expect(isStopped(video), isTrue);
      expect(isStopped(audio), isFalse);
      expect(isStopped(secondVideo), isFalse);
    });

    test('a receive transceiver of the same kind lets the last send one stop', () async {
      final send = await add('audio');
      await add('audio', direction: rtc.TransceiverDirection.RecvOnly);

      await stop([send]);

      expect(isStopped(send), isTrue);
    });

    test('a stopped or rejected transceiver does not count as live', () async {
      final removed = await add('video');
      final stoppedBefore = await add('video');
      await stoppedBefore.stop();
      final rejected = await add('video');
      rejected.state.currentDirection = rtc.TransceiverDirection.Stopped;

      await stop([removed]);

      expect(isStopped(removed), isFalse);
    });

    test('waits for the answer to a pending offer before stopping', () async {
      final removed = await add('video');
      await add('video');
      await pc.setLocalDescription(await pc.createOffer());
      final offers = pc.createdOffers;

      transport.stopTransceiversBeforeNextOffer([removed]);
      await transport.createAndSendOffer();
      expect(isStopped(removed), isFalse, reason: 'an offer still waits for its answer');

      await transport.setRemoteDescription(await pc.createAnswer());

      expect(isStopped(removed), isTrue);
      expect(removed.state.stoppedAfterOffers, offers, reason: 'stopped before the next offer');
      expect(pc.createdOffers, offers + 1);
    });

    test('stops a transceiver no offer included yet only once one gave it a mid', () async {
      await add('video');
      final removed = await add('video', negotiated: false);

      await stop([removed]);
      expect(isStopped(removed), isFalse, reason: 'without a mid the stop could reach another transceiver');

      await transport.setRemoteDescription(await pc.createAnswer());
      await transport.createAndSendOffer();
      expect(isStopped(removed), isTrue);
    });

    test('a stop that fails does not end the others', () async {
      final failing = await add('video');
      failing.state.stopError = StateError('stop failed');
      final removed = await add('video');
      await add('video');

      await stop([failing, removed]);

      expect(isStopped(removed), isTrue);
    });
  });

  group('unpublish', () {
    late E2EContainer container;

    Future<void> connect({required int serverProtocol}) async {
      resetMockDataChannels();
      container = E2EContainer();
      container.serverInfo = lk_models.ServerInfo(version: '1.10.0', protocol: serverProtocol);
      await container.connectRoom();
    }

    tearDown(() async {
      await container.dispose();
    });

    MockPeerConnection publisherPc() => container.engine.publisher!.pc as MockPeerConnection;

    Future<LocalAudioTrack> publishedAudio(String sid) async {
      final mediaTrack = FakeMediaStreamTrack(id: 'audio-$sid', kind: 'audio');
      final track = LocalAudioTrack(
        TrackSource.microphone,
        FakeMediaStream('stream-$sid'),
        mediaTrack,
        const AudioCaptureOptions(),
      );
      track.transceiver = await publisherPc().addTransceiver(
        track: mediaTrack,
        kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio,
        init: rtc.RTCRtpTransceiverInit(direction: rtc.TransceiverDirection.SendOnly),
      );
      publisherPc().assignMids();
      final participant = container.room.localParticipant!;
      participant.addTrackPublication(
        LocalTrackPublication<LocalAudioTrack>(
          participant: participant,
          info: lk_models.TrackInfo(sid: sid, type: lk_models.TrackType.AUDIO),
          track: track,
        ),
      );
      return track;
    }

    Future<void> waitForOffer(MockPeerConnection pc, {required int after}) async {
      for (var i = 0; i < 100 && pc.createdOffers <= after; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(pc.createdOffers, greaterThan(after), reason: 'the unpublish never negotiated');
    }

    test('stops the transceiver before the offer that removes it, on protocol 19', () async {
      await connect(serverProtocol: 19);
      final track = await publishedAudio('TR_audio_a');
      final transceiver = track.transceiver! as MockRtpTransceiver;
      await publishedAudio('TR_audio_b');
      final offers = publisherPc().createdOffers;

      await container.room.localParticipant!.removePublishedTrack('TR_audio_a');
      await waitForOffer(publisherPc(), after: offers);

      expect(transceiver.state.direction, rtc.TransceiverDirection.Stopped);
      expect(transceiver.state.stoppedAfterOffers, offers, reason: 'stopped after the offer went out');
      expect(track.transceiver, isNull, reason: 'a stopped sender rejects replaceTrack');
    });

    test('keeps the transceivers on a server before protocol 19', () async {
      await connect(serverProtocol: 18);
      final track = await publishedAudio('TR_audio_a');
      final transceiver = track.transceiver! as MockRtpTransceiver;
      await publishedAudio('TR_audio_b');

      final offers = publisherPc().createdOffers;

      await container.room.localParticipant!.removePublishedTrack('TR_audio_a');
      await waitForOffer(publisherPc(), after: offers);

      expect(transceiver.state.direction, isNot(rtc.TransceiverDirection.Stopped));
      expect(track.transceiver, same(transceiver));
    });

    test('keeps the last live transceiver of a kind', () async {
      await connect(serverProtocol: 19);
      final track = await publishedAudio('TR_audio_a');
      final transceiver = track.transceiver! as MockRtpTransceiver;
      final offers = publisherPc().createdOffers;

      await container.room.localParticipant!.removePublishedTrack('TR_audio_a');
      await waitForOffer(publisherPc(), after: offers);

      expect(transceiver.state.direction, isNot(rtc.TransceiverDirection.Stopped));
      expect(track.transceiver, isNull, reason: 'the track is unpublished either way');
    });

    test('stops the transceivers of backup codecs too', () async {
      await connect(serverProtocol: 19);
      final pc = publisherPc();
      final mediaTrack = FakeMediaStreamTrack(id: 'camera', kind: 'video');
      final track = LocalVideoTrack(
        TrackSource.camera,
        FakeMediaStream('camera-stream'),
        mediaTrack,
        const CameraCaptureOptions(),
      );
      final init = rtc.RTCRtpTransceiverInit(direction: rtc.TransceiverDirection.SendOnly);
      track.transceiver = await pc.addTransceiver(
        track: mediaTrack,
        kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: init,
      );
      final backup = track.addSimulcastTrack('vp8', []);
      backup.transceiver = await pc.addTransceiver(
        track: mediaTrack,
        kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: init,
      );
      backup.sender = backup.transceiver!.sender;
      // a subscribed video keeps the connection's video alive
      await pc.addTransceiver(
        kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: rtc.RTCRtpTransceiverInit(direction: rtc.TransceiverDirection.RecvOnly),
      );
      final primary = track.transceiver! as MockRtpTransceiver;
      final backupTransceiver = backup.transceiver! as MockRtpTransceiver;
      final participant = container.room.localParticipant!;
      participant.addTrackPublication(
        LocalTrackPublication<LocalVideoTrack>(
          participant: participant,
          info: lk_models.TrackInfo(sid: 'TR_camera', type: lk_models.TrackType.VIDEO),
          track: track,
        ),
      );

      pc.assignMids();
      final offers = pc.createdOffers;

      await participant.removePublishedTrack('TR_camera');
      await waitForOffer(pc, after: offers);

      expect(primary.state.direction, rtc.TransceiverDirection.Stopped);
      expect(backupTransceiver.state.direction, rtc.TransceiverDirection.Stopped);
      expect(backup.transceiver, isNull);
    });
  });
}
