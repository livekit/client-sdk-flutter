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

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:sdp_transform/sdp_transform.dart' as sdp_transform;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/native.dart';
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';

import 'package:livekit_client/src/core/transport.dart'
    show Transport, mungeAudioFrameDurationForAnswer, readAudioFrameMids, midOfSender, midsByMsidTrackId;

// Our offer: a microphone on mid 0, a screen share audio track on mid 1, a camera on mid 2.
// Mid 3 is a receive-only audio section with no msid, as a single peer connection offer has.
const offerSdp = '''v=0
o=- 0 0 IN IP4 127.0.0.1
s=-
t=0 0
a=group:BUNDLE 0 1 2 3
m=audio 9 UDP/TLS/RTP/SAVPF 111 63
c=IN IP4 0.0.0.0
a=mid:0
a=sendonly
a=msid:stream mic-track
a=rtpmap:111 opus/48000/2
a=rtpmap:63 red/48000/2
a=fmtp:111 minptime=10;useinbandfec=1
a=fmtp:63 111/111
m=audio 9 UDP/TLS/RTP/SAVPF 111
c=IN IP4 0.0.0.0
a=mid:1
a=sendonly
a=msid:stream share-audio-track
a=rtpmap:111 opus/48000/2
a=fmtp:111 minptime=10;useinbandfec=1
m=video 9 UDP/TLS/RTP/SAVPF 96
c=IN IP4 0.0.0.0
a=mid:2
a=sendonly
a=msid:stream camera-track
a=rtpmap:96 VP8/90000
m=audio 9 UDP/TLS/RTP/SAVPF 111
c=IN IP4 0.0.0.0
a=mid:3
a=recvonly
a=rtpmap:111 opus/48000/2
a=fmtp:111 minptime=10;useinbandfec=1
''';

// The server's answer: no msid on any section.
const answerSdp = '''v=0
o=- 0 0 IN IP4 127.0.0.1
s=-
t=0 0
a=group:BUNDLE 0 1 2 3
m=audio 9 UDP/TLS/RTP/SAVPF 111 63
c=IN IP4 0.0.0.0
a=mid:0
a=recvonly
a=rtpmap:111 opus/48000/2
a=rtpmap:63 red/48000/2
a=fmtp:111 minptime=10;useinbandfec=1
a=fmtp:63 111/111
m=audio 9 UDP/TLS/RTP/SAVPF 111
c=IN IP4 0.0.0.0
a=mid:1
a=recvonly
a=rtpmap:111 opus/48000/2
a=fmtp:111 minptime=10;useinbandfec=1
m=video 9 UDP/TLS/RTP/SAVPF 96
c=IN IP4 0.0.0.0
a=mid:2
a=recvonly
a=rtpmap:96 VP8/90000
m=audio 9 UDP/TLS/RTP/SAVPF 111
c=IN IP4 0.0.0.0
a=mid:3
a=sendonly
a=msid:server-stream remote-track
a=rtpmap:111 opus/48000/2
a=fmtp:111 minptime=10;useinbandfec=1
''';

/// The `a=ptime` value of each section of [sdp], keyed by mid.
Map<String, int?> ptimeByMid(String sdp) => {
  for (final media in sdp_transform.parse(sdp)['media'] as List) '${media['mid']}': media['ptime'] as int?,
};

class _FakeTransceiver implements rtc.RTCRtpTransceiver {
  _FakeTransceiver(String senderId, this.mid) : sender = _FakeSender(senderId);

  @override
  final String mid;

  @override
  final rtc.RTCRtpSender sender;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSender implements rtc.RTCRtpSender {
  _FakeSender(this.senderId);

  @override
  final String senderId;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('mungeAudioFrameDurationForAnswer', () {
    test('writes ptime only on the audio section of the requested track', () {
      final munged = mungeAudioFrameDurationForAnswer(answerSdp, offerSdp, {'mic-track': 10});

      expect(ptimeByMid(munged), {'0': 10, '1': null, '2': null, '3': null});
      expect(munged, contains('a=ptime:10'));
    });

    test('returns the answer unchanged without a matching track', () {
      expect(mungeAudioFrameDurationForAnswer(answerSdp, offerSdp, {}), answerSdp);
      expect(mungeAudioFrameDurationForAnswer(answerSdp, offerSdp, {'other-track': 10}), answerSdp);
      expect(mungeAudioFrameDurationForAnswer(answerSdp, offerSdp, {'camera-track': 10}), answerSdp);
    });

    test('matches the msid track id exactly, not as a substring', () {
      expect(mungeAudioFrameDurationForAnswer(answerSdp, offerSdp, {'mic': 10}), answerSdp);
      expect(mungeAudioFrameDurationForAnswer(answerSdp, offerSdp, {'stream': 10}), answerSdp);
    });

    test('skips a receive-only section without msid', () {
      // Mid 3 has no msid in our offer, but the answer's section carries one (remote-track).
      // Sections are matched through the offer only, so an msid in the answer is never used.
      final munged = mungeAudioFrameDurationForAnswer(answerSdp, offerSdp, {'remote-track': 10});

      expect(munged, answerSdp);
      expect(ptimeByMid(munged)['3'], isNull);
    });

    test('finds the section by the sender mid when the msid carries another track id', () {
      // Firefox writes its own track ids into a=msid, so only the transceiver mid names the track.
      final offer = offerSdp.replaceAll('mic-track', '{firefox-id}');

      expect(mungeAudioFrameDurationForAnswer(answerSdp, offer, {'mic-track': 10}), answerSdp);

      final munged = mungeAudioFrameDurationForAnswer(
        answerSdp,
        offer,
        {'mic-track': 10},
        midByCid: {'mic-track': '0'},
      );
      expect(ptimeByMid(munged), {'0': 10, '1': null, '2': null, '3': null});
    });

    test('prefers the sender mid over the msid match', () {
      final munged = mungeAudioFrameDurationForAnswer(
        answerSdp,
        offerSdp,
        {'mic-track': 10},
        midByCid: {'mic-track': '1'},
      );

      expect(ptimeByMid(munged), {'0': null, '1': 10, '2': null, '3': null});
    });

    test('falls back to the msid match for a track without a mid', () {
      final munged = mungeAudioFrameDurationForAnswer(
        answerSdp,
        offerSdp,
        {'mic-track': 10, 'share-audio-track': 20},
        midByCid: {'share-audio-track': '1'},
      );

      expect(ptimeByMid(munged), {'0': 10, '1': 20, '2': null, '3': null});
    });

    test('still matches by msid when the sender mids cannot be read (web transceiver without a mid)', () {
      final midByCid = readAudioFrameMids({
        'camera-track': () => throw StateError('no mid yet'),
        'mic-track': () => '',
      });

      expect(midByCid, isEmpty);
      final munged = mungeAudioFrameDurationForAnswer(answerSdp, offerSdp, {
        'mic-track': 10,
      }, midByCid: midByCid);
      expect(ptimeByMid(munged), {'0': 10, '1': null, '2': null, '3': null});
    });

    test('leaves an inactive section untouched', () {
      // a track that was unpublished keeps its mid, but its section is inactive
      final answer = answerSdp.replaceFirst('a=mid:0\na=recvonly', 'a=mid:0\na=inactive');
      final offer = offerSdp.replaceFirst('a=mid:0\na=sendonly', 'a=mid:0\na=inactive');

      expect(answer, contains('a=inactive'));

      final munged = mungeAudioFrameDurationForAnswer(answer, offer, {'mic-track': 10}, midByCid: {'mic-track': '0'});

      expect(munged, answer);
    });

    test('returns the answer unchanged when it already carries the value', () {
      final once = mungeAudioFrameDurationForAnswer(answerSdp, offerSdp, {'mic-track': 10});

      expect(mungeAudioFrameDurationForAnswer(once, offerSdp, {'mic-track': 10}), once);
    });

    test('handles several tracks with different values', () {
      final munged = mungeAudioFrameDurationForAnswer(answerSdp, offerSdp, {'mic-track': 10, 'share-audio-track': 20});

      expect(ptimeByMid(munged), {'0': 10, '1': 20, '2': null, '3': null});
    });
  });

  group('Transport.setRemoteDescription', () {
    Future<Transport> transportWithOffer() async {
      final transport = await Transport.create(MockPeerConnection.create, connectOptions: const ConnectOptions());
      addTearDown(transport.dispose);
      await transport.pc.setLocalDescription(rtc.RTCSessionDescription(offerSdp, 'offer'));
      return transport;
    }

    test('applies an answer with ptime on the microphone section only', () async {
      final transport = await transportWithOffer();
      transport.setTrackAudioFrameDuration('mic-track', 10);

      await transport.setRemoteDescription(rtc.RTCSessionDescription(answerSdp, 'answer'));

      final applied = await transport.pc.getRemoteDescription();
      expect(applied?.type, 'answer');
      expect(ptimeByMid(applied!.sdp!), {'0': 10, '1': null, '2': null, '3': null});
    });

    test('applies the answer as is when no frame length is set', () async {
      final transport = await transportWithOffer();

      await transport.setRemoteDescription(rtc.RTCSessionDescription(answerSdp, 'answer'));

      expect((await transport.pc.getRemoteDescription())?.sdp, answerSdp);
    });

    test('applies the answer as is after the track is cleared', () async {
      final transport = await transportWithOffer();
      transport.setTrackAudioFrameDuration('mic-track', 10);
      transport.setTrackAudioFrameDuration('mic-track', null);

      await transport.setRemoteDescription(rtc.RTCSessionDescription(answerSdp, 'answer'));

      expect((await transport.pc.getRemoteDescription())?.sdp, answerSdp);
    });
  });

  group('LocalParticipant', () {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const webrtcChannel = MethodChannel('FlutterWebRTC.Method');
    late E2EContainer container;
    var micCount = 0;

    setUp(() {
      micCount = 0;
      messenger.setMockMethodCallHandler(webrtcChannel, (call) async {
        if (call.method == 'getUserMedia') {
          micCount++;
          return <String, dynamic>{
            'streamId': 'stream-$micCount',
            'audioTracks': [
              <String, dynamic>{'id': 'mic-$micCount', 'label': 'mic', 'kind': 'audio', 'enabled': true},
            ],
            'videoTracks': <dynamic>[],
          };
        }
        return null;
      });
      messenger.setMockMethodCallHandler(Native.channel, (call) async => true);
      container = E2EContainer();
    });

    tearDown(() async {
      await container.dispose();
      messenger.setMockMethodCallHandler(webrtcChannel, null);
      messenger.setMockMethodCallHandler(Native.channel, null);
    });

    test('registers the frame length on publish and clears it on unpublish', () async {
      await container.connectRoom();
      final track = await LocalAudioTrack.create();
      final participant = container.room.localParticipant!;
      final publish = participant.publishAudioTrack(
        track,
        publishOptions: const AudioPublishOptions(frameDurationMs: 10),
      );

      lk_rtc.AddTrackRequest? request;
      for (var i = 0; i < 100 && request == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        request = container.wsConnector.sentData
            .map(lk_rtc.SignalRequest.fromBuffer)
            .where((r) => r.hasAddTrack())
            .map((r) => r.addTrack)
            .firstOrNull;
      }
      expect(request, isNotNull, reason: 'the SDK never sent an AddTrackRequest');
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          trackPublished: lk_rtc.TrackPublishedResponse(
            cid: request!.cid,
            track: lk_models.TrackInfo(sid: 'TR_audio', type: lk_models.TrackType.AUDIO),
          ),
        ).writeToBuffer(),
      );
      await publish;

      final publisher = container.room.engine.publisher!;
      expect(publisher.audioFrameDurations, {request.cid: 10});
      expect(publisher.audioFrameTransceivers.keys, [request.cid]);

      await participant.removePublishedTrack('TR_audio');
      expect(publisher.audioFrameDurations, isEmpty);
      expect(publisher.audioFrameTransceivers, isEmpty);
    });

    test('clears the registration after restartTrack replaced the media track id', () async {
      await container.connectRoom();
      final track = await LocalAudioTrack.create();
      final participant = container.room.localParticipant!;
      final publish = participant.publishAudioTrack(
        track,
        publishOptions: const AudioPublishOptions(frameDurationMs: 10),
      );

      lk_rtc.AddTrackRequest? request;
      for (var i = 0; i < 100 && request == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        request = container.wsConnector.sentData
            .map(lk_rtc.SignalRequest.fromBuffer)
            .where((r) => r.hasAddTrack())
            .map((r) => r.addTrack)
            .firstOrNull;
      }
      expect(request, isNotNull, reason: 'the SDK never sent an AddTrackRequest');
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          trackPublished: lk_rtc.TrackPublishedResponse(
            cid: request!.cid,
            track: lk_models.TrackInfo(sid: 'TR_audio', type: lk_models.TrackType.AUDIO),
          ),
        ).writeToBuffer(),
      );
      await publish;

      final publisher = container.room.engine.publisher!;
      await track.restartTrack();
      expect(track.getCid(), isNot(request.cid), reason: 'restartTrack must give the track a new media track id');
      expect(publisher.audioFrameDurations, {request.cid: 10});

      await participant.removePublishedTrack('TR_audio');
      expect(publisher.audioFrameDurations, isEmpty);
      expect(publisher.audioFrameTransceivers, isEmpty);
    });

    test('forgets the transceiver when the frame length is cleared or registered again', () async {
      await container.connectRoom();
      final publisher = container.room.engine.publisher!;
      final transceiver = MockRtpTransceiver(MockRtpSender(null));

      publisher.setTrackAudioFrameTransceiver('mic-track', transceiver);
      expect(publisher.audioFrameTransceivers, isEmpty, reason: 'no frame length is registered for the track');

      publisher.setTrackAudioFrameDuration('mic-track', 10);
      publisher.setTrackAudioFrameTransceiver('mic-track', transceiver);
      expect(publisher.audioFrameTransceivers, {'mic-track': transceiver});

      // a new publish must not read the transceiver of the previous one
      publisher.setTrackAudioFrameDuration('mic-track', 10);
      expect(publisher.audioFrameTransceivers, isEmpty);

      publisher.setTrackAudioFrameTransceiver('mic-track', transceiver);
      publisher.setTrackAudioFrameDuration('mic-track', null);
      expect(publisher.audioFrameDurations, isEmpty);
      expect(publisher.audioFrameTransceivers, isEmpty);
    });
  });

  group('readAudioFrameMids', () {
    test('skips a read that throws, gives null or gives an empty mid, and keeps the rest', () {
      final midByCid = readAudioFrameMids({
        'no-transceiver': () => null,
        'empty-mid': () => '',
        'throwing-mid': () => throw StateError('no mid yet'),
        'mic-track': () => '0',
        'share-audio-track': () => '1',
      });

      expect(midByCid, {'mic-track': '0', 'share-audio-track': '1'});
    });

    test('reads the mid when called, so a transceiver that gets its mid later is found', () {
      String? mid;
      final readers = {'mic-track': () => mid};

      expect(readAudioFrameMids(readers), isEmpty);
      mid = '0';
      expect(readAudioFrameMids(readers), {'mic-track': '0'});
    });
  });

  group('midsByMsidTrackId', () {
    test('names the audio sections of the offer by the track id in their msid', () {
      expect(midsByMsidTrackId(offerSdp), {'mic-track': '0', 'share-audio-track': '1'});
    });

    test('finds a section by the id of the stored sender when the cid is not in the msid', () {
      // the stored native snapshot has the sender id but no mid; libwebrtc wrote that id into a=msid
      final stored = _FakeTransceiver('sender-1', '');
      final offer = offerSdp.replaceAll('mic-track', 'sender-1');

      final mid = midsByMsidTrackId(offer)[stored.sender.senderId];
      expect(mid, '0');
      final munged = mungeAudioFrameDurationForAnswer(
        answerSdp,
        offer,
        {'mic-track': 10},
        midByCid: {'mic-track': mid!},
      );
      expect(ptimeByMid(munged), {'0': 10, '1': null, '2': null, '3': null});
      expect(midsByMsidTrackId(offer)['other-sender'], isNull, reason: 'an unmatched sender needs a fresh list');
    });
  });

  group('midOfSender', () {
    test('finds the assigned mid in a fresh snapshot when the stored one was empty', () {
      // addTransceiver returned a native snapshot without a mid; a later getTransceivers has it
      final stored = _FakeTransceiver('sender-1', '');
      final fresh = [_FakeTransceiver('sender-0', '5'), _FakeTransceiver('sender-1', '0')];

      expect(stored.mid, isEmpty);
      expect(midOfSender(fresh, stored.sender.senderId), '0');
      expect(midOfSender(fresh, 'sender-2'), isNull);
      expect(midOfSender([_FakeTransceiver('sender-1', '')], 'sender-1'), isNull);
    });

    test('finds the section of a republished track whose msid no longer carries the cid', () {
      // Android gives a republished track a new sender id, which the offer writes into a=msid
      final offer = offerSdp.replaceAll('mic-track', 'new-sender-id');
      final midByCid = readAudioFrameMids({
        'mic-track': () => midOfSender([_FakeTransceiver('sender-1', '0')], 'sender-1'),
      });

      expect(mungeAudioFrameDurationForAnswer(answerSdp, offer, {'mic-track': 10}), answerSdp);
      final munged = mungeAudioFrameDurationForAnswer(answerSdp, offer, {'mic-track': 10}, midByCid: midByCid);
      expect(ptimeByMid(munged), {'0': 10, '1': null, '2': null, '3': null});
    });
  });

  group('AudioPublishOptions.frameDurationMs', () {
    test('defaults to null, so WebRTC keeps its own frame length', () {
      expect(const AudioPublishOptions().frameDurationMs, isNull);
    });

    test('is kept and replaced by copyWith', () {
      const options = AudioPublishOptions(frameDurationMs: 10);
      expect(options.copyWith(dtx: false).frameDurationMs, 10);
      expect(options.copyWith(frameDurationMs: 20).frameDurationMs, 20);
    });

    test('rejects a value that is not positive', () {
      expect(() => AudioPublishOptions(frameDurationMs: 0), throwsA(isA<AssertionError>()));
      expect(() => AudioPublishOptions(frameDurationMs: -10), throwsA(isA<AssertionError>()));
    });
  });
}
