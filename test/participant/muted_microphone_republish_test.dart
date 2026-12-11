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

// A microphone muted with stopAudioCaptureOnMute keeps working across a full
// reconnect: it is republished in the muted state without restarting its
// capture, and unmuting it afterwards brings the microphone back.

@Timeout(Duration(seconds: 10))
library;

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/internal/events.dart';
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
    // The microphone is created through getUserMedia, and unmuting restarts it
    // the same way.
    messenger.setMockMethodCallHandler(webrtcChannel, (call) async {
      if (call.method == 'getUserMedia') {
        return <String, dynamic>{
          'streamId': 'stream-1',
          'audioTracks': [
            <String, dynamic>{'id': 'mic-1', 'label': 'mic', 'kind': 'audio', 'enabled': true},
          ],
          'videoTracks': <dynamic>[],
        };
      }
      return null;
    });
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

  /// Every AddTrackRequest the SDK sent so far, oldest first.
  List<lk_rtc.AddTrackRequest> addTrackRequests() => ws.sentData
      .map(lk_rtc.SignalRequest.fromBuffer)
      .where((request) => request.hasAddTrack())
      .map((request) => request.addTrack)
      .toList();

  /// Answers the [index]th AddTrackRequest the way the server does, echoing the
  /// muted state the SDK asked for.
  Future<lk_rtc.AddTrackRequest> answerAddTrack(int index) async {
    for (var i = 0; i < 200; i++) {
      final requests = addTrackRequests();
      if (requests.length > index) {
        final request = requests[index];
        ws.onData(
          lk_rtc.SignalResponse(
            trackPublished: lk_rtc.TrackPublishedResponse(
              cid: request.cid,
              track: lk_models.TrackInfo(
                sid: 'sid_${request.cid}',
                type: lk_models.TrackType.AUDIO,
                muted: request.muted,
              ),
            ),
          ).writeToBuffer(),
        );
        return request;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('the SDK never sent AddTrackRequest ${index + 1}');
  }

  Future<LocalTrackPublication<LocalAudioTrack>> publishMicrophone(LocalAudioTrack track) async {
    final published = room.localParticipant!.publishAudioTrack(track);
    await answerAddTrack(0);
    return published;
  }

  /// Runs the republish a full reconnect does, answering the AddTrackRequest of
  /// each track.
  Future<void> republishAllTracks({required int addTrackRequestsSoFar}) async {
    final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    container.engine.events.emit(const EngineRestartedEvent());
    await answerAddTrack(addTrackRequestsSoFar);
    await reconnected;
  }

  LocalTrackPublication<LocalAudioTrack> microphonePublication() =>
      room.localParticipant!.trackPublications.values.whereType<LocalTrackPublication<LocalAudioTrack>>().single;

  test('a muted microphone is republished without restarting its capture', () async {
    final track = _CountingAudioTrack('mic-1');
    await publishMicrophone(track);
    expect(track.startCalls, 1);

    await room.localParticipant!.setMicrophoneEnabled(false);
    expect(track.muted, isTrue);
    expect(track.isActive, isFalse, reason: 'stopAudioCaptureOnMute should stop the capture');

    await republishAllTracks(addTrackRequestsSoFar: 1);

    final publication = microphonePublication();
    expect(publication.track, same(track));
    expect(publication.muted, isTrue, reason: 'the microphone came back unmuted');
    expect(track.startCalls, 1, reason: 'republishing a muted microphone started its capture again');
    expect(track.isActive, isFalse);
    expect(
      publication.track!.transceiver?.sender.track,
      isNull,
      reason: 'the stopped media track was attached to the new transceiver',
    );
  });

  test('unmuting after the reconnect attaches a new capture', () async {
    final track = _CountingAudioTrack('mic-1');
    await publishMicrophone(track);
    await room.localParticipant!.setMicrophoneEnabled(false);
    await republishAllTracks(addTrackRequestsSoFar: 1);

    await room.localParticipant!.setMicrophoneEnabled(true);

    final publication = microphonePublication();
    expect(track.isActive, isTrue, reason: 'the microphone was not started again');
    expect(track.muted, isFalse);
    expect(
      publication.track!.transceiver?.sender.track,
      isNotNull,
      reason: 'the new capture never reached the sender',
    );
  });

  test('an active microphone is attached to the new transceiver', () async {
    final track = _CountingAudioTrack('mic-1');
    await publishMicrophone(track);

    await republishAllTracks(addTrackRequestsSoFar: 1);

    final publication = microphonePublication();
    expect(publication.track, same(track));
    expect(publication.muted, isFalse);
    expect(publication.track!.transceiver?.sender.track, same(track.mediaStreamTrack));
  });
}

/// Counts how often the SDK starts capture, which a muted microphone must not do.
class _CountingAudioTrack extends LocalAudioTrack {
  int startCalls = 0;

  _CountingAudioTrack(String id)
    : super(
        TrackSource.microphone,
        FakeMediaStream('local_stream'),
        FakeMediaStreamTrack(id: id, kind: 'audio'),
        const AudioCaptureOptions(),
      );

  @override
  Future<void> startCapture() async {
    startCalls++;
    await super.startCapture();
  }
}
