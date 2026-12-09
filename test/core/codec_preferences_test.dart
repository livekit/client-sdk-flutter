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

import 'dart:async';

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import '../mock/e2e_container.dart';
import '../mock/mediastream_mock.dart';
import '../mock/peerconnection_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const webrtcChannel = MethodChannel('FlutterWebRTC.Method');

  late E2EContainer container;

  setUp(() async {
    resetMockDataChannels();
    messenger.setMockMethodCallHandler(webrtcChannel, (call) async {
      if (call.method != 'getRtpReceiverCapabilities') return null;
      // like Android, any kind other than video gets the audio capabilities
      final video = (call.arguments as Map)['kind'] == 'video';
      return <String, dynamic>{
        'codecs': [
          if (video) ...[
            <String, dynamic>{'mimeType': 'video/VP8', 'clockRate': 90000},
            <String, dynamic>{'mimeType': 'video/VP9', 'clockRate': 90000},
          ] else
            <String, dynamic>{'mimeType': 'audio/opus', 'clockRate': 48000, 'channels': 2},
        ],
        'headerExtensions': <dynamic>[],
        'fecMechanisms': <dynamic>[],
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(webrtcChannel, null));
    container = E2EContainer();
    await container.connectRoom();
  });

  tearDown(() async {
    await container.dispose();
  });

  LocalVideoTrack camera() => LocalVideoTrack(
    TrackSource.camera,
    FakeMediaStream('camera-stream'),
    FakeMediaStreamTrack(id: 'camera', kind: 'video'),
    const CameraCaptureOptions(),
  );

  test('sets codec preferences before an offer can include the transceiver', () async {
    final publisher = container.engine.publisher!;
    final pc = publisher.pc as MockPeerConnection;
    final offers = pc.createdOffers;
    final release = Completer<void>();
    pc.setCodecPreferencesGate = release.future;

    final added = container.engine.createTransceiverRTCRtpSender(
      camera(),
      const VideoPublishOptions(videoCodec: 'vp9'),
      null,
    );
    await pc.setCodecPreferencesHeld.future;
    final offer = publisher.createAndSendOffer();
    await pumpEventQueue();
    expect(pc.createdOffers, offers, reason: 'no offer while the preferences are being set');

    release.complete();
    final transceiver = await added as MockRtpTransceiver;
    await offer;

    expect(transceiver.state.codecPreferences?.first.mimeType, 'video/VP9');
    expect(pc.createdOffers, offers + 1);
  });

  test('orders the video codecs of a backup codec transceiver', () async {
    final track = camera();
    final publication = LocalTrackPublication(
      participant: container.room.localParticipant!,
      info: lk_models.TrackInfo(sid: 'TR_camera'),
      track: track,
    );
    final backup = SimulcastTrackInfo(
      codec: 'vp9',
      mediaStreamTrack: FakeMediaStreamTrack(id: 'camera-backup', kind: 'video'),
    );

    final sender = await container.engine.createSimulcastTransceiverSender(track, backup, null, publication, 'vp9');

    final pc = container.engine.publisher!.pc as MockPeerConnection;
    final transceiver =
        (await pc.getTransceivers()).firstWhere((t) => t.sender.senderId == sender.senderId) as MockRtpTransceiver;
    expect(transceiver.state.codecPreferences?.first.mimeType, 'video/VP9');
  });
}
