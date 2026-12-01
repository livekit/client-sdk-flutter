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
import '../mock/e2e_container.dart';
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

class _FakeReceiver implements rtc.RTCRtpReceiver {
  @override
  String get receiverId => 'receiver';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('Transport', () {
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
  });

  group('Engine', () {
    late E2EContainer container;

    setUp(() async {
      container = E2EContainer();
      await container.connectRoom();
      // A mapping from the server makes getTrackIdForReceiver search the transceivers.
      final offer = offerResponse.deepCopy();
      offer.offer.midToTrackId['0'] = 'TR_mapped';
      container.wsConnector.onData(offer.writeToBuffer());
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });

    tearDown(() async {
      await container.dispose();
    });

    test('withPublisherOfferLock takes the lock of the publisher', () async {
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

    test('reading the transceivers for a received track waits for the work under the lock', () async {
      final subscriber = container.engine.subscriber!;
      final subscriberPc = subscriber.pc as MockPeerConnection;
      final work = Completer<void>();
      final locked = subscriber.withOfferLock(() => work.future);

      final lookup = container.engine.getTrackIdForReceiver(_FakeReceiver());
      await pumpEventQueue();
      expect(subscriberPc.getTransceiversCalls, 0);

      work.complete();
      await locked;
      await lookup;
      expect(subscriberPc.getTransceiversCalls, 1);
    });

    test('getTrackIdForReceiver is null without a receiver', () async {
      expect(await container.engine.getTrackIdForReceiver(null), isNull);
    });
  });
}
