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

// A resume in dual peer connection mode used to set restartingIce on the
// subscriber after awaiting the publisher's ICE restart offer. If the server's
// subscriber offer was applied during that wait, it cleared the flag, and
// setting it again held every later candidate with no further offer to flush
// them. The subscriber then never connected and the resume timed out.

@Timeout(Duration(seconds: 15))
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';

class _RecordingPeerConnection extends MockPeerConnection {
  final List<String?> addedCandidates = [];
  Completer<void>? holdNextOffer;
  int offers = 0;

  @override
  Future<void> addCandidate(rtc.RTCIceCandidate candidate) async {
    addedCandidates.add(candidate.candidate);
  }

  @override
  Future<rtc.RTCSessionDescription> createOffer([Map<String, dynamic>? constraints]) async {
    offers++;
    final hold = holdNextOffer;
    if (hold != null) {
      holdNextOffer = null;
      await hold.future;
    }
    return super.createOffer(constraints);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('subscriber candidates are applied after a resume whose subscriber offer arrived first', () async {
    resetMockDataChannels();
    final pcs = <_RecordingPeerConnection>[];
    final container = E2EContainer(
      peerConnectionCreate: (Map<String, dynamic> configuration, [Map<String, dynamic>? constraints]) async {
        final pc = _RecordingPeerConnection();
        pcs.add(pc);
        return pc;
      },
    );
    addTearDown(container.dispose);

    await container.connectRoom(singlePeerConnection: false);
    expect(container.engine.subscriber, isNotNull);

    final ws = container.wsConnector;
    // Publishing makes the resume restart ICE on the publisher, which is the
    // await the subscriber offer can land in.
    await container.engine.negotiate();
    int? offerId;
    for (var i = 0; i < 200 && offerId == null; i++) {
      final ids = ws.sentData
          .map(lk_rtc.SignalRequest.fromBuffer)
          .where((request) => request.hasOffer())
          .map((request) => request.offer.id)
          .toList();
      if (ids.isNotEmpty) {
        offerId = ids.last;
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }
    expect(offerId, isNotNull, reason: 'publishing sent no offer');
    ws.onData(
      lk_rtc.SignalResponse(
        answer: lk_rtc.SessionDescription(type: 'answer', sdp: 'v=0\r\na=ice-ufrag:remote0\r\n', id: offerId),
      ).writeToBuffer(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final publisherPc = container.engine.publisher!.pc as _RecordingPeerConnection;
    final subscriberPc = container.engine.subscriber!.pc as _RecordingPeerConnection;
    final offersBefore = publisherPc.offers;
    final hold = Completer<void>();
    publisherPc.holdNextOffer = hold;

    final previous = ws.handlers;
    ws.onDispose();
    for (var i = 0; i < 200 && identical(ws.handlers, previous); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(identical(ws.handlers, previous), isFalse, reason: 'the SDK never re-opened the signal connection');
    expect(isResumeUri(ws.uri!), isTrue, reason: 'the first attempt must be a resume');

    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    for (var i = 0; i < 200 && publisherPc.holdNextOffer != null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(publisherPc.holdNextOffer, isNull, reason: 'the resume never started the publisher ICE restart offer');
    expect(publisherPc.offers, greaterThan(offersBefore));

    // The subscriber offer arrives while the publisher restart offer is still
    // being created, and the subscriber is not connected yet.
    subscriberPc.connectionState = rtc.RTCPeerConnectionState.RTCPeerConnectionStateDisconnected;
    ws.onData(
      lk_rtc.SignalResponse(
        offer: lk_rtc.SessionDescription(type: 'offer', sdp: 'v=0\r\nsubscriber-resume-offer'),
      ).writeToBuffer(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    subscriberPc.connectionState = rtc.RTCPeerConnectionState.RTCPeerConnectionStateDisconnected;

    hold.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    const candidate = 'candidate:1 1 UDP 2130706431 192.0.2.1 5000 typ host';
    ws.onData(
      lk_rtc.SignalResponse(
        trickle: lk_rtc.TrickleRequest(
          candidateInit: json.encode({'candidate': candidate, 'sdpMid': '0', 'sdpMLineIndex': 0}),
          target: lk_rtc.SignalTarget.SUBSCRIBER,
        ),
      ).writeToBuffer(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(
      subscriberPc.addedCandidates,
      contains(candidate),
      reason: 'a subscriber candidate after the resume offer must be added, not held',
    );
    expect(container.engine.subscriber!.restartingIce, isFalse);
  });
}
