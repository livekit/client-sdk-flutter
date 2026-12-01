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

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:protobuf/protobuf.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/core/transport.dart' show Transport;
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/mediastream_mock.dart';
import '../mock/peerconnection_mock.dart';
import 'signal_client_test.dart' show offerResponse;

/// A peer connection whose remote description takes as long to apply as the test decides.
class _GatedPeerConnection extends MockPeerConnection {
  /// While set, [setRemoteDescription] waits for it.
  Completer<void>? remoteDescriptionGate;

  /// Completes when a [setRemoteDescription] call starts.
  final remoteDescriptionStarted = Completer<void>();

  final applied = <rtc.RTCSessionDescription>[];

  @override
  Future<void> setRemoteDescription(rtc.RTCSessionDescription description) async {
    if (!remoteDescriptionStarted.isCompleted) remoteDescriptionStarted.complete();
    await remoteDescriptionGate?.future;
    applied.add(description);
    await super.setRemoteDescription(description);
  }
}

void main() {
  late E2EContainer container;
  late MockPeerConnection publisherPc;

  setUp(() async {
    container = E2EContainer();
    await container.connectRoom();
    publisherPc = container.engine.publisher!.pc as MockPeerConnection;
  });

  tearDown(() async {
    await container.dispose();
  });

  group('getTrackIdForReceiver', () {
    setUp(() async {
      final offer = offerResponse.deepCopy();
      offer.offer.midToTrackId['0'] = 'TR_mapped';
      container.wsConnector.onData(offer.writeToBuffer());
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });

    test('resolves a reported mid without reading the transceivers', () async {
      final subscriberPc = container.engine.subscriber!.pc as MockPeerConnection;
      final readsBefore = subscriberPc.getTransceiversCalls + publisherPc.getTransceiversCalls;

      expect(await container.engine.getTrackIdForReceiver(null, mid: '0'), 'TR_mapped');

      expect(subscriberPc.getTransceiversCalls + publisherPc.getTransceiversCalls, readsBefore);
    });

    test('a track event that carries a mid subscribes the mapped track', () async {
      final subscribed = container.room.events.waitFor<TrackSubscribedEvent>(
        filter: (event) => event.publication.sid == 'TR_mapped',
        duration: const Duration(seconds: 1),
      );
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          update: lk_rtc.ParticipantUpdate(
            participants: [
              lk_models.ParticipantInfo(
                sid: 'PA_remote',
                identity: 'remote',
                version: 1,
                state: lk_models.ParticipantInfo_State.ACTIVE,
                tracks: [
                  lk_models.TrackInfo(
                    sid: 'TR_mapped',
                    name: 'TR_mapped',
                    type: lk_models.TrackType.AUDIO,
                    source: lk_models.TrackSource.MICROPHONE,
                  ),
                ],
              ),
            ],
          ),
        ).writeToBuffer(),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // The track id is one the peer connection generated, so only the mid can map it.
      container.engine.events.emit(
        EngineTrackAddedEvent(
          track: FakeMediaStreamTrack(id: 'generated-track-id', kind: 'audio'),
          stream: FakeMediaStream('PA_remote|stream'),
          receiver: null,
          mid: '0',
        ),
      );

      expect((await subscribed).participant.identity, 'remote');
    });

    test('is null for a mid the server did not map', () async {
      expect(await container.engine.getTrackIdForReceiver(null, mid: '7'), isNull);
    });

    test('is null without a mid or a receiver', () async {
      expect(await container.engine.getTrackIdForReceiver(null), isNull);
      expect(await container.engine.getTrackIdForReceiver(null, mid: ''), isNull);
    });
  });

  group('offer lock', () {
    late _GatedPeerConnection pc;
    late Transport transport;
    final remoteOffer = rtc.RTCSessionDescription('sdp', 'offer');

    setUp(() async {
      pc = _GatedPeerConnection();
      transport = await Transport.create(
        (Map<String, dynamic> configuration, [Map<String, dynamic>? constraints]) async => pc,
        connectOptions: const ConnectOptions(),
      );
      addTearDown(transport.dispose);
    });

    test('a remote description waits for the work under the lock', () async {
      final work = Completer<void>();
      final locked = transport.withOfferLock(() => work.future);

      final applying = transport.setRemoteDescription(remoteOffer);
      await pumpEventQueue();
      expect(pc.applied, isEmpty);

      work.complete();
      await locked;
      await applying;
      expect(pc.applied, [remoteOffer]);
    });

    test('work under the lock waits for a remote description being applied', () async {
      pc.remoteDescriptionGate = Completer<void>();
      final applying = transport.setRemoteDescription(remoteOffer);
      await pc.remoteDescriptionStarted.future;

      var ran = false;
      final locked = transport.withOfferLock(() async => ran = true);
      await pumpEventQueue();
      expect(ran, isFalse);

      pc.remoteDescriptionGate!.complete();
      await applying;
      await locked;
      expect(ran, isTrue);
    });

    test('an offer waits for the work under the lock', () async {
      final offers = <rtc.RTCSessionDescription>[];
      transport.onOffer = (offer, _) => offers.add(offer);
      final work = Completer<void>();
      final locked = transport.withOfferLock(() => work.future);

      final offering = transport.createAndSendOffer();
      await pumpEventQueue();
      expect(offers, isEmpty);

      work.complete();
      await locked;
      await offering;
      expect(offers, hasLength(1));
    });

    test('the engine takes the lock of its publisher', () async {
      final work = Completer<void>();
      final locked = container.engine.withPublisherOfferLock(() => work.future);

      var ran = false;
      final other = container.engine.publisher!.withOfferLock(() async => ran = true);
      await pumpEventQueue();
      expect(ran, isFalse);

      work.complete();
      await locked;
      await other;
      expect(ran, isTrue);
    });
  });
}
