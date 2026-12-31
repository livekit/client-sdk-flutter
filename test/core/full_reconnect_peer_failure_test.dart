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

// Peer connection failures while a full reconnect runs (#1339). A new peer connection can report
// FAILED and then connect before the re-join ends. It used to request another full reconnect,
// which the attempt dispatched once it succeeded, so a re-join that always flickered repeated
// forever at attempt 1.

@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCIceConnectionState, RTCPeerConnectionState;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/transport.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';
import 'signal_client_test.dart' show joinResponse, offerResponse;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;
  late MockWebSocketConnector ws;
  late List<RoomEvent> events;

  setUp(() {
    resetMockDataChannels();
    container = E2EContainer();
    room = container.room;
    ws = container.wsConnector;
    events = [];
  });

  tearDown(() async {
    await container.dispose();
  });

  void listen() => room.events.listen(events.add);

  List<int> attempts() => events.whereType<RoomAttemptReconnectEvent>().map((e) => e.attempt).toList();

  /// Waits until the SDK opens a new signal socket. Returns its URI, or null if none opened.
  Future<Uri?> newSocket(Object? previous, {int maxWaitMs = 2000}) async {
    for (var i = 0; i < maxWaitMs ~/ 10 && identical(ws.handlers, previous); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return identical(ws.handlers, previous) ? null : ws.uri;
  }

  /// Waits until the join response replaced [old] with a new transport.
  Future<void> newTransport(Transport? Function() current, Transport? old) async {
    for (var i = 0; i < 200 && (current() == null || identical(current(), old)); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(identical(current(), old), isFalse, reason: 'the join created no new peer connection');
  }

  MockPeerConnection subscriberPc() => container.engine.subscriber!.pc as MockPeerConnection;
  MockPeerConnection publisherPc() => container.engine.publisher!.pc as MockPeerConnection;

  void flicker(MockPeerConnection pc, RTCIceConnectionState state) {
    pc.iceConnectionState = RTCIceConnectionState.RTCIceConnectionStateChecking;
    pc.iceConnectionState = state;
  }

  group('dual PC', () {
    setUp(() async {
      await container.connectRoom();
      listen();
    });

    /// Starts a full reconnect and returns the handlers of its socket.
    Future<Object?> startFullReconnect() async {
      final previous = ws.handlers;
      container.engine.setFullReconnectOnNext(true);
      ws.onDispose();
      final uri = await newSocket(previous);
      expect(uri, isNotNull, reason: 'the full reconnect never opened a socket');
      expect(uri!.queryParameters['reconnect'], isNull, reason: 'the attempt must re-join, not resume');
      return ws.handlers;
    }

    /// Answers a re-join. [beforeOffer] runs once the new peer connections exist, before the
    /// subscriber offer that connects them.
    Future<void> answerRejoin({void Function()? beforeOffer}) async {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      final oldSubscriber = container.engine.subscriber;
      ws.onData(joinResponse.writeToBuffer());
      await newTransport(() => container.engine.subscriber, oldSubscriber);
      beforeOffer?.call();
      ws.onData(offerResponse.writeToBuffer());
    }

    Future<void> reconnected() => room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));

    test('a clean full reconnect is followed by nothing', () async {
      final handlers = await startFullReconnect();
      await answerRejoin();
      await reconnected();

      expect(await newSocket(handlers, maxWaitMs: 1000), isNull);
      expect(attempts(), [1]);
    });

    test('a subscriber that fails and then connects during a full reconnect re-joins once', () async {
      final handlers = await startFullReconnect();
      await answerRejoin(beforeOffer: () => flicker(subscriberPc(), RTCIceConnectionState.RTCIceConnectionStateFailed));
      await reconnected();

      expect(
        await newSocket(handlers, maxWaitMs: 1500),
        isNull,
        reason: 'the recovered failure started another re-join',
      );
      expect(events.whereType<RoomReconnectingEvent>(), hasLength(1));
      expect(events.whereType<RoomReconnectedEvent>(), hasLength(1));
      expect(attempts(), [1], reason: 'the failure was requested again while the attempt ran');
      expect(container.engine.fullReconnectOnNext, isFalse);
    });

    test('a subscriber that disconnects and then connects during a full reconnect re-joins once', () async {
      final handlers = await startFullReconnect();
      await answerRejoin(
        beforeOffer: () => flicker(subscriberPc(), RTCIceConnectionState.RTCIceConnectionStateDisconnected),
      );
      await reconnected();

      expect(await newSocket(handlers, maxWaitMs: 1500), isNull, reason: 'the recovered disconnect started a re-join');
      expect(attempts(), [1], reason: 'the disconnect was requested again while the attempt ran');
    });

    test('a peer connection still failed when the re-join ends fails the attempt and counts it', () async {
      // The publisher is not needed to finish the re-join, so only the check at its end sees it.
      var handlers = await startFullReconnect();
      void failPublisher() => publisherPc().connectionState = RTCPeerConnectionState.RTCPeerConnectionStateFailed;
      await answerRejoin(beforeOffer: failPublisher);

      for (final attempt in [2, 3]) {
        final uri = await newSocket(handlers, maxWaitMs: 3000);
        expect(uri, isNotNull, reason: 'the failed publisher was left alone');
        expect(uri!.queryParameters['reconnect'], isNull, reason: 'a failed peer connection needs a re-join');
        expect(attempts().last, attempt, reason: 'the failed attempt was not counted');
        handlers = ws.handlers;
        await answerRejoin(beforeOffer: attempt == 2 ? failPublisher : null);
      }
      await reconnected();
      expect(await newSocket(handlers, maxWaitMs: 1000), isNull);

      expect(attempts(), [1, 2, 3], reason: 'retries must back off and count towards the limit');
      expect(events.whereType<RoomReconnectedEvent>(), hasLength(1), reason: 'a failed re-join was reported done');
    });

    test('a peer connection closed when the re-join ends fails the attempt', () async {
      final handlers = await startFullReconnect();
      await answerRejoin(
        beforeOffer: () => publisherPc().connectionState = RTCPeerConnectionState.RTCPeerConnectionStateClosed,
      );

      final uri = await newSocket(handlers, maxWaitMs: 3000);
      expect(uri, isNotNull, reason: 'the closed publisher was left alone');
      expect(uri!.queryParameters['reconnect'], isNull);
      expect(attempts().last, 2, reason: 'the failed attempt was not counted');
      expect(events.whereType<RoomReconnectedEvent>(), isEmpty, reason: 'a failed re-join was reported done');
    });

    test('a disconnect during the re-join closes its peer connections and starts no retry', () async {
      // The closed peer connections belong to the disconnect, not to a failed attempt.
      final handlers = await startFullReconnect();
      Future<void>? disconnecting;
      await answerRejoin(beforeOffer: () => disconnecting = room.disconnect());
      await disconnecting;

      expect(await newSocket(handlers, maxWaitMs: 1500), isNull, reason: 'the disconnect was retried as a failure');
      expect(attempts(), [1]);
      expect(events.whereType<RoomReconnectedEvent>(), isEmpty);
      expect(room.connectionState, ConnectionState.disconnected);
    });

    test('a RECONNECT leave during a full reconnect that flickers still re-joins after it', () async {
      // What #1199 keeps: a request from the server is not one of the attempt's own peer connections.
      final handlers = await startFullReconnect();
      ws.onData(
        lk_rtc.SignalResponse(
          leave: lk_rtc.LeaveRequest(
            action: lk_rtc.LeaveRequest_Action.RECONNECT,
            reason: lk_models.DisconnectReason.STATE_MISMATCH,
          ),
        ).writeToBuffer(),
      );
      await answerRejoin(beforeOffer: () => flicker(subscriberPc(), RTCIceConnectionState.RTCIceConnectionStateFailed));
      await reconnected();

      final uri = await newSocket(handlers);
      expect(uri, isNotNull, reason: 'the Leave was dropped');
      expect(uri!.queryParameters['reconnect'], isNull);
      expect(events.whereType<RoomReconnectingEvent>(), hasLength(2));
    });

    test('a peer connection that fails after a full reconnect is handled again', () async {
      final handlers = await startFullReconnect();
      await answerRejoin();
      await reconnected();

      subscriberPc().connectionState = RTCPeerConnectionState.RTCPeerConnectionStateFailed;
      final uri = await newSocket(handlers);
      expect(uri, isNotNull, reason: 'a failure after the re-join was ignored');
      expect(uri!.queryParameters['reconnect'], isNull);
    });

    test('a RECONNECT leave that waited while a full reconnect replaced its socket re-joins once', () async {
      // The resume's reconnect response holds the serialized signal handlers, and the Leave waits
      // behind it. A peer failure ends the resume meanwhile and the full reconnect starts.
      final previous = ws.handlers;
      ws.onDispose();
      final resumeUri = await newSocket(previous);
      expect(resumeUri!.queryParameters['reconnect'], '1', reason: 'the attempt must be a resume');
      final resumeHandlers = ws.handlers;

      final gate = Completer<void>();
      publisherPc().setConfigurationGate = gate.future;
      ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
      await publisherPc().setConfigurationHeld.future;
      subscriberPc().connectionState = RTCPeerConnectionState.RTCPeerConnectionStateFailed;
      ws.onData(
        lk_rtc.SignalResponse(
          leave: lk_rtc.LeaveRequest(
            action: lk_rtc.LeaveRequest_Action.RECONNECT,
            reason: lk_models.DisconnectReason.STATE_MISMATCH,
          ),
        ).writeToBuffer(),
      );
      final uri = await newSocket(resumeHandlers);
      expect(uri, isNotNull, reason: 'the resume went on');
      expect(uri!.queryParameters['reconnect'], isNull, reason: 'a failed peer connection needs a re-join');
      gate.complete();
      final handlers = ws.handlers;
      await answerRejoin();
      await reconnected();

      expect(await newSocket(handlers, maxWaitMs: 1500), isNull, reason: 'the Leave started a second re-join');
      expect(events.whereType<RoomReconnectedEvent>(), hasLength(1));
    });

    test('a peer connection that fails during a resume still ends it and re-joins', () async {
      final previous = ws.handlers;
      ws.onDispose();
      final resumeUri = await newSocket(previous);
      expect(resumeUri!.queryParameters['reconnect'], '1', reason: 'the attempt must be a resume');

      final resumeHandlers = ws.handlers;
      subscriberPc().connectionState = RTCPeerConnectionState.RTCPeerConnectionStateFailed;
      ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());

      final uri = await newSocket(resumeHandlers);
      expect(uri, isNotNull, reason: 'the resume went on');
      expect(uri!.queryParameters['reconnect'], isNull, reason: 'a failed peer connection needs a re-join');
      expect(events.whereType<RoomReconnectedEvent>(), isEmpty);
    });
  });

  group('single PC', () {
    int offerCount() => ws.sentData.map(lk_rtc.SignalRequest.fromBuffer).where((r) => r.hasOffer()).length;

    /// Answers the next publisher offer after [count] offers were sent.
    Future<void> answerNextOffer(int count) async {
      for (var i = 0; i < 300 && offerCount() <= count; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final offers = ws.sentData.map(lk_rtc.SignalRequest.fromBuffer).where((r) => r.hasOffer()).toList();
      expect(offers.length, greaterThan(count), reason: 'the SDK sent no publisher offer');
      ws.onData(
        lk_rtc.SignalResponse(
          answer: lk_rtc.SessionDescription(type: 'answer', sdp: 'v=0\r\n', id: offers.last.offer.id),
        ).writeToBuffer(),
      );
    }

    test('a publisher that fails and then connects during a full reconnect re-joins once', () async {
      final connected = container.connectRoom(connectOptions: const ConnectOptions(singlePeerConnection: true));
      await answerNextOffer(0);
      await connected;
      expect(container.engine.subscriber, isNull, reason: 'expected one peer connection');
      listen();

      final previous = ws.handlers;
      container.engine.setFullReconnectOnNext(true);
      ws.onDispose();
      expect(await newSocket(previous), isNotNull);
      final handlers = ws.handlers;

      final oldPublisher = container.engine.publisher;
      final offers = offerCount();
      ws.onData(joinResponse.writeToBuffer());
      await newTransport(() => container.engine.publisher, oldPublisher);
      flicker(publisherPc(), RTCIceConnectionState.RTCIceConnectionStateFailed);
      await answerNextOffer(offers);
      await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));

      expect(
        await newSocket(handlers, maxWaitMs: 1500),
        isNull,
        reason: 'the recovered failure started another re-join',
      );
      expect(events.whereType<RoomReconnectingEvent>(), hasLength(1));
      expect(attempts(), [1]);
    });
  });
}
