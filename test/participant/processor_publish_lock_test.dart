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

// A track processor that never finishes onPublish must not hold the publish
// lock: the track is already published and live when the processor runs, and a
// held lock leaves the microphone impossible to mute for the rest of the
// session.

@Timeout(Duration(seconds: 10))
library;

import 'dart:async';

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/native.dart';
import '../mock/e2e_container.dart';
import '../mock/mediastream_mock.dart';
import '../mock/websocket_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const webrtcChannel = MethodChannel('FlutterWebRTC.Method');

  late E2EContainer container;
  late Room room;
  late MockWebSocketConnector ws;

  setUp(() async {
    messenger.setMockMethodCallHandler(webrtcChannel, (call) async => null);
    messenger.setMockMethodCallHandler(Native.channel, (call) async => true);
    container = E2EContainer();
    room = container.room;
    ws = container.wsConnector;
    await container.connectRoom();
  });

  tearDown(() async {
    await container.dispose();
    messenger.setMockMethodCallHandler(webrtcChannel, null);
    messenger.setMockMethodCallHandler(Native.channel, null);
  });

  /// Answers the [index]th AddTrackRequest the way the server does.
  Future<void> answerAddTrack(int index) async {
    for (var i = 0; i < 200; i++) {
      final requests = ws.sentData
          .map(lk_rtc.SignalRequest.fromBuffer)
          .where((request) => request.hasAddTrack())
          .map((request) => request.addTrack)
          .toList();
      if (requests.length > index) {
        final request = requests[index];
        ws.onData(
          lk_rtc.SignalResponse(
            trackPublished: lk_rtc.TrackPublishedResponse(
              cid: request.cid,
              track: lk_models.TrackInfo(sid: 'sid_${request.cid}', type: lk_models.TrackType.AUDIO),
            ),
          ).writeToBuffer(),
        );
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('the SDK never sent AddTrackRequest ${index + 1}');
  }

  test('a processor that never finishes onPublish does not hold the publish lock', () async {
    final track = LocalAudioTrack(
      TrackSource.microphone,
      FakeMediaStream('local_stream'),
      FakeMediaStreamTrack(id: 'mic-1', kind: 'audio'),
      const AudioCaptureOptions(),
    );
    final processor = _HangingProcessor();
    await track.setProcessor(processor);

    final participant = room.localParticipant!;
    final published = participant.publishAudioTrack(track);
    await answerAddTrack(0);
    await published.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('publishAudioTrack waited for the processor'),
    );
    expect(processor.onPublishCalls, 1);

    await participant
        .setMicrophoneEnabled(false)
        .timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail('the mute waited for the processor'),
        );
    expect(track.muted, isTrue);
  });
}

/// A processor whose [onPublish] never resolves, like a noise filter waiting on
/// a server round-trip that never comes back.
class _HangingProcessor implements TrackProcessor<AudioProcessorOptions> {
  final Completer<void> _never = Completer<void>();
  int onPublishCalls = 0;

  @override
  String get name => 'hanging';

  @override
  Future<void> init(AudioProcessorOptions options) async {}

  @override
  Future<void> restart(AudioProcessorOptions options) async {}

  @override
  Future<void> destroy() async {}

  @override
  Future<void> onPublish(Room room) {
    onPublishCalls++;
    return _never.future;
  }

  @override
  Future<void> onUnpublish() async {}

  @override
  rtc.MediaStreamTrack? get processedTrack => null;
}
