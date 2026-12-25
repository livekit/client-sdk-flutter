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

// Reconnect-request bookkeeping: a request must not be dropped because another
// attempt was running, and the escalation implied by a request's reason must
// not be lost when a later request replaces it.
//
// The first test ports rust-sdks' `test_resume_escalation_sticks_across_cycles`
// (livekit/tests/peer_connection_signaling_test.rs). That test needs a live SFU,
// two participants and a published sine track, and observes the escalation via
// `LocalTrackRepublished` because only the full-reconnect path republishes.
// Here the mock transport lets us inject the concurrent request directly and
// observe the escalation as `RoomReconnectingEvent`, which only the full path
// emits.

@Timeout(Duration(seconds: 10))
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCPeerConnectionState;
import 'package:logging/logging.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/types/internal.dart';
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;
  late MockWebSocketConnector ws;

  setUp(() async {
    resetMockDataChannels();
    container = E2EContainer();
    room = container.room;
    ws = container.wsConnector;
    await container.connectRoom();
  });

  tearDown(() async {
    await container.dispose();
  });

  /// Spin until the SDK opens a new signal socket, returning its URI.
  Future<Uri> awaitNewSocket(Object? previousHandlers, {int maxWaitMs = 2000}) async {
    for (var i = 0; i < maxWaitMs ~/ 10 && identical(ws.handlers, previousHandlers); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(identical(ws.handlers, previousHandlers), isFalse, reason: 'SDK never re-opened the signal connection');
    return ws.uri!;
  }

  test('a full-reconnect request arriving mid-resume ends the resume and re-joins', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);

    // Cycle 1: a resume, with a full-reconnect request injected while it runs.
    final firstHandlers = ws.handlers;
    ws.onDispose();
    final resumeUri = await awaitNewSocket(firstHandlers);
    expect(isResumeUri(resumeUri), isTrue, reason: 'cycle 1 must be a resume');

    // What a server `Leave{RECONNECT}` mid-resume does.
    container.engine.setFullReconnectOnNext(true);

    final resumeHandlers = ws.handlers;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());

    // The resume stops at once, and cycle 2 is the full reconnect the request asked for.
    final restartUri = await awaitNewSocket(resumeHandlers);
    expect(isResumeUri(restartUri), isFalse, reason: 'cycle 2 must re-join, not resume');
    await cancel();

    expect(
      roomEvents.whereType<RoomResumingEvent>(),
      isNotEmpty,
      reason: 'cycle 1 must have been a resume, otherwise the cross-cycle behavior is not under test',
    );
    expect(
      roomEvents.whereType<RoomReconnectingEvent>(),
      isNotEmpty,
      reason: 'the mid-attempt full-reconnect request must still be honored',
    );
    expect(
      roomEvents.whereType<RoomReconnectedEvent>(),
      isEmpty,
      reason: 'a resume the server gave up on must not be reported done',
    );
  });

  test('a resume ended by a full reconnect request does not use up a retry', () async {
    final attempts = <int>[];
    final cancel = room.events.listen((event) {
      if (event is RoomAttemptReconnectEvent) attempts.add(event.attempt);
    });

    final firstHandlers = ws.handlers;
    ws.onDispose();
    final resumeUri = await awaitNewSocket(firstHandlers);
    expect(isResumeUri(resumeUri), isTrue, reason: 'cycle 1 must be a resume');

    // A peer connection fails while the resume waits for its reconnect response. The full
    // reconnect that follows is attempt 1 again: on the last allowed attempt, counting the
    // ended resume would close the room without ever trying the full reconnect.
    final resumeHandlers = ws.handlers;
    unawaited(container.engine.handleReconnect(ClientDisconnectReason.peerConnectionFailed));
    final restartUri = await awaitNewSocket(resumeHandlers);
    await cancel();

    expect(isResumeUri(restartUri), isFalse, reason: 'cycle 2 must re-join');
    expect(attempts.toSet(), {1}, reason: 'the ended resume was counted as a failed attempt');
  });

  test('a RECONNECT leave and close while a response is applied re-join without using up a retry', () async {
    final attempts = <int>[];
    final cancel = room.events.listen((event) {
      if (event is RoomAttemptReconnectEvent) attempts.add(event.attempt);
    });

    final firstHandlers = ws.handlers;
    ws.onDispose();
    await awaitNewSocket(firstHandlers);

    // The reconnect response is still being applied, so the Leave waits behind it in the
    // serialized signal handlers while the socket closes.
    final subscriber = container.primaryTransport.pc as MockPeerConnection;
    final gate = Completer<void>();
    subscriber.setConfigurationGate = gate.future;
    final resumeHandlers = ws.handlers;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await subscriber.setConfigurationHeld.future;
    ws.onData(
      lk_rtc.SignalResponse(
        leave: lk_rtc.LeaveRequest(
          action: lk_rtc.LeaveRequest_Action.RECONNECT,
          reason: lk_models.DisconnectReason.STATE_MISMATCH,
        ),
      ).writeToBuffer(),
    );
    ws.onDispose();

    final restartUri = await awaitNewSocket(resumeHandlers);
    expect(isResumeUri(restartUri), isFalse, reason: 'the retry must be the requested re-join');

    // The queued Leave runs only now, while the re-join is in progress. It was already acted on,
    // so it must not request another full reconnect after this one.
    subscriber.setConfigurationGate = null;
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await cancel();

    expect(container.engine.fullReconnectOnNext, isFalse, reason: 'the Leave requested a second full reconnect');
    expect(attempts.toSet(), {1}, reason: 'the resume the server gave up on was counted as a failed attempt');
  });

  test('a full reconnect request does not turn a certificate pinning failure into a retry', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);
    final retries = <EngineAttemptReconnectEvent>[];
    final cancelRetries = container.engine.events.listen((event) {
      if (event is EngineAttemptReconnectEvent) retries.add(event);
    });

    // The resume's dial is held, and fails pinning once released.
    final dial = Completer<void>();
    ws
      ..connectGate = dial.future
      ..connectError = CertificatePinningException('Certificate pin mismatch', host: 'www.example.com');
    final attempt = container.engine.attemptReconnect(ClientDisconnectReason.signal);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // A full reconnect is requested while the resume dials. Pinning still ends the room.
    container.engine.setFullReconnectOnNext(true);
    dial.complete();
    await attempt.timeout(const Duration(seconds: 2));

    // Closed by the attempt itself, not by a retry that failed pinning again later.
    expect(container.engine.isClosed, isTrue, reason: 'the pinning failure did not end the room');
    expect(retries, isEmpty, reason: 'the pinning failure was retried');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await cancel();
    await cancelRetries();

    expect(roomEvents.whereType<RoomDisconnectedEvent>().map((event) => event.reason), [
      DisconnectReason.signalingConnectionFailure,
    ]);
  });

  test('the close of the old socket does not resume a re-join that already finished', () async {
    final firstHandlers = ws.handlers;
    ws.onDispose();
    await awaitNewSocket(firstHandlers);

    // The reconnect response is still being applied, so the Leave and the close wait behind it in
    // the serialized signal handlers.
    final subscriber = container.primaryTransport.pc as MockPeerConnection;
    final gate = Completer<void>();
    subscriber.setConfigurationGate = gate.future;
    final resumeHandlers = ws.handlers;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await subscriber.setConfigurationHeld.future;
    ws.onData(
      lk_rtc.SignalResponse(
        leave: lk_rtc.LeaveRequest(
          action: lk_rtc.LeaveRequest_Action.RECONNECT,
          reason: lk_models.DisconnectReason.STATE_MISMATCH,
        ),
      ).writeToBuffer(),
    );
    ws.onDispose();

    // The re-join finishes before the old handlers run.
    await awaitNewSocket(resumeHandlers);
    final rejoinHandlers = ws.handlers;
    final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    await container.answerJoin();
    await reconnected;

    // The queued close of the old socket must leave the new one alone.
    subscriber.setConfigurationGate = null;
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(identical(ws.handlers, rejoinHandlers), isTrue, reason: 'a stale close replaced the re-joined socket');
  });

  test('an escalating reason is not lost when a later request replaces it', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);
    final previousHandlers = ws.handlers;

    // A PeerConnection failure demands a full reconnect. The socket close that
    // follows lands a second request whose reason (`signal`) implies only a
    // resume, and it replaces the first request's pending timer.
    unawaited(container.engine.handleReconnect(ClientDisconnectReason.peerConnectionFailed));
    await container.engine.handleReconnect(ClientDisconnectReason.signal);

    final uri = await awaitNewSocket(previousHandlers);
    await cancel();

    expect(isResumeUri(uri), isFalse, reason: 'the peer-connection failure must still force a re-join');
    expect(roomEvents.whereType<RoomReconnectingEvent>(), isNotEmpty);
    expect(roomEvents.whereType<RoomResumingEvent>(), isEmpty);
  });

  test('a peer failure reported mid-resume ends the resume and re-joins', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);

    final firstHandlers = ws.handlers;
    ws.onDispose();
    final resumeUri = await awaitNewSocket(firstHandlers);
    expect(isResumeUri(resumeUri), isTrue, reason: 'cycle 1 must be a resume');

    // The real request path, not a direct flag write: a PeerConnection reports
    // failed while the resume is in flight. handleReconnect records the
    // escalation, which ends the running resume.
    unawaited(container.engine.handleReconnect(ClientDisconnectReason.peerConnectionFailed));

    final resumeHandlers = ws.handlers;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());

    final restartUri = await awaitNewSocket(resumeHandlers);
    await cancel();

    expect(isResumeUri(restartUri), isFalse, reason: 'the peer failure must still force a re-join');
    expect(roomEvents.whereType<RoomReconnectingEvent>(), isNotEmpty);
    expect(container.engine.fullReconnectOnNext, isFalse, reason: 'the request must be consumed, not left stale');
    expect(
      roomEvents.whereType<RoomReconnectedEvent>(),
      isEmpty,
      reason: 'the failed resume must not be reported done',
    );
  });

  test('a RECONNECT leave ends a resume that is waiting for the primary connection', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);

    final firstHandlers = ws.handlers;
    ws.onDispose();
    final resumeUri = await awaitNewSocket(firstHandlers);
    expect(isResumeUri(resumeUri), isTrue, reason: 'cycle 1 must be a resume');

    // The primary peer connection is down, so the resume has to wait for it.
    (container.engine.primary!.pc as MockPeerConnection).connectionState =
        RTCPeerConnectionState.RTCPeerConnectionStateDisconnected;
    // With one peer connection the mock answers the restart offer at once, which would end the wait.
    container.autoAnswerOffers = false;

    // Marks that the resume has reached its wait for the primary connection.
    var waitingForPrimary = false;
    final previousLogLevel = Logger.root.level;
    Logger.root.level = Level.ALL;
    final logSub = Logger.root.onRecord.listen((record) {
      if (record.message.contains('resumeConnection: Waiting for primary to connect')) {
        waitingForPrimary = true;
      }
    });
    addTearDown(() async {
      await logSub.cancel();
      Logger.root.level = previousLogLevel;
    });
    final resumeHandlers = ws.handlers;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    // The resume starts waiting for the primary right after it logs that it waits, with
    // no await in between, so from here the Leave arrives during that wait.
    for (var i = 0; i < 200 && !(waitingForPrimary || container.engine.publisher!.restartingIce); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      waitingForPrimary || container.engine.publisher!.restartingIce,
      isTrue,
      reason: 'the resume never waited for the primary',
    );
    expect(roomEvents.whereType<RoomReconnectedEvent>(), isEmpty, reason: 'the resume must still be waiting');

    // The server gives up on the session. The resume used to keep waiting for
    // the primary until its timeout, 10 seconds by default.
    ws.onData(
      lk_rtc.SignalResponse(
        leave: lk_rtc.LeaveRequest(
          action: lk_rtc.LeaveRequest_Action.RECONNECT,
          reason: lk_models.DisconnectReason.STATE_MISMATCH,
        ),
      ).writeToBuffer(),
    );

    final restartUri = await awaitNewSocket(resumeHandlers);
    await cancel();

    expect(isResumeUri(restartUri), isFalse, reason: 'the next attempt must re-join');
    expect(roomEvents.whereType<RoomReconnectedEvent>(), isEmpty, reason: 'the resume must not be reported done');
  });

  test('a signal drop while the resume waits for the primary retries the resume at once', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);

    final firstHandlers = ws.handlers;
    ws.onDispose();
    await awaitNewSocket(firstHandlers);

    // The primary peer connection is down, so the resume has to wait for it.
    (container.engine.primary!.pc as MockPeerConnection).connectionState =
        RTCPeerConnectionState.RTCPeerConnectionStateDisconnected;
    // With one peer connection the mock answers the restart offer at once, which would end the wait.
    container.autoAnswerOffers = false;
    // Marks that the resume has reached its wait for the primary connection.
    var waitingForPrimary = false;
    final previousLogLevel = Logger.root.level;
    Logger.root.level = Level.ALL;
    final logSub = Logger.root.onRecord.listen((record) {
      if (record.message.contains('resumeConnection: Waiting for primary to connect')) {
        waitingForPrimary = true;
      }
    });
    addTearDown(() async {
      await logSub.cancel();
      Logger.root.level = previousLogLevel;
    });
    final resumeHandlers = ws.handlers;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    for (var i = 0; i < 200 && !(waitingForPrimary || container.engine.publisher!.restartingIce); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      waitingForPrimary || container.engine.publisher!.restartingIce,
      isTrue,
      reason: 'the resume never waited for the primary',
    );

    // The socket closes during the wait. The resume used to keep waiting for the primary until
    // its timeout, 10 seconds by default.
    final sinceDrop = Stopwatch()..start();
    ws.onDispose();
    final retryUri = await awaitNewSocket(resumeHandlers);
    await cancel();

    expect(isResumeUri(retryUri), isTrue, reason: 'a lost signal connection is resumed again');
    expect(sinceDrop.elapsed, lessThan(const Duration(seconds: 2)));
    expect(roomEvents.whereType<RoomReconnectedEvent>(), isEmpty);
  });

  test('a signal drop before the reconnect response retries the resume at once', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);

    final firstHandlers = ws.handlers;
    ws.onDispose();
    final resumeUri = await awaitNewSocket(firstHandlers);
    expect(isResumeUri(resumeUri), isTrue, reason: 'cycle 1 must be a resume');

    // The socket closes before the server answers, with no Leave, so the next attempt resumes
    // again rather than waiting out the reconnect response timeout.
    final resumeHandlers = ws.handlers;
    final sinceDrop = Stopwatch()..start();
    ws.onDispose();
    final retryUri = await awaitNewSocket(resumeHandlers);
    await cancel();

    expect(isResumeUri(retryUri), isTrue, reason: 'a lost signal connection is resumed again');
    expect(sinceDrop.elapsed, lessThan(const Duration(seconds: 2)));
    expect(roomEvents.whereType<RoomReconnectedEvent>(), isEmpty);

    // The next resume succeeds, so the abort of the first one did not carry over.
    (container.engine.primary!.pc as MockPeerConnection).connectionState =
        RTCPeerConnectionState.RTCPeerConnectionStateConnected;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 2));
  });

  test('the reconnect response of a replaced socket does not complete the next resume', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);

    final firstHandlers = ws.handlers;
    ws.onDispose();
    await awaitNewSocket(firstHandlers);

    // The first response is still being applied when its socket closes. A second one waits behind
    // it in the serialized signal handlers.
    final subscriber = container.primaryTransport.pc as MockPeerConnection;
    final gate = Completer<void>();
    subscriber.setConfigurationGate = gate.future;
    final resumeHandlers = ws.handlers;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await subscriber.setConfigurationHeld.future;
    ws.onData(
      lk_rtc.SignalResponse(
        reconnect: lk_rtc.ReconnectResponse(
          iceServers: [
            lk_rtc.ICEServer(urls: ['turn:stale.example.com']),
          ],
        ),
      ).writeToBuffer(),
    );
    ws.onDispose();
    await awaitNewSocket(resumeHandlers);

    // The retry waits for its own response, so neither old response changes anything.
    subscriber.setConfigurationGate = null;
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(roomEvents.whereType<RoomReconnectedEvent>(), isEmpty, reason: 'a stale response completed the resume');
    expect(
      '${subscriber.appliedConfiguration}',
      isNot(contains('stale.example.com')),
      reason: 'a stale response was applied',
    );

    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 2));
    await cancel();
  });

  test('a close of the old socket before the resume dials does not abort the resume', () async {
    final engineEvents = <EngineEvent>[];
    final cancel = container.engine.events.listen(engineEvents.add);

    final previous = ws.handlers;
    final attempt = container.engine.attemptReconnect(ClientDisconnectReason.peerConnectionClosed);
    // The old socket closes while the attempt is still in its checks before the dial, as after a
    // Leave with the RESUME action.
    ws.onDispose();
    await awaitNewSocket(previous);
    final resumeHandlers = ws.handlers;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await attempt.timeout(const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await cancel();

    expect(engineEvents.whereType<EngineResumedEvent>(), hasLength(1), reason: 'the resume was aborted');
    expect(identical(ws.handlers, resumeHandlers), isTrue, reason: 'the SDK opened another socket');
  });

  test('a disconnect while the resume waits for the primary ends the attempt at once', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);

    // The primary peer connection is down, so the resume has to wait for it.
    (container.engine.primary!.pc as MockPeerConnection).connectionState =
        RTCPeerConnectionState.RTCPeerConnectionStateDisconnected;
    // With one peer connection the mock answers the restart offer at once, which would end the wait.
    container.autoAnswerOffers = false;
    final previous = ws.handlers;
    final attempt = container.engine.attemptReconnect(ClientDisconnectReason.leaveReconnect);
    await awaitNewSocket(previous);
    // Marks that the resume has reached its wait for the primary connection.
    var waitingForPrimary = false;
    final previousLogLevel = Logger.root.level;
    Logger.root.level = Level.ALL;
    final logSub = Logger.root.onRecord.listen((record) {
      if (record.message.contains('resumeConnection: Waiting for primary to connect')) {
        waitingForPrimary = true;
      }
    });
    addTearDown(() async {
      await logSub.cancel();
      Logger.root.level = previousLogLevel;
    });
    final resumeHandlers = ws.handlers;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    for (var i = 0; i < 200 && !(waitingForPrimary || container.engine.publisher!.restartingIce); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      waitingForPrimary || container.engine.publisher!.restartingIce,
      isTrue,
      reason: 'the resume never waited for the primary',
    );

    await room.disconnect();
    // The attempt ends right away, not when the primary wait times out.
    await attempt.timeout(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await cancel();

    expect(roomEvents.whereType<RoomReconnectedEvent>(), isEmpty);
    expect(roomEvents.whereType<RoomDisconnectedEvent>(), hasLength(1));
    expect(identical(ws.handlers, resumeHandlers), isTrue, reason: 'the SDK reconnected after the disconnect');
    expect(container.engine.isClosed, isTrue);
  });

  test('a RECONNECT leave in place of the reconnect response ends the resume', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);

    final firstHandlers = ws.handlers;
    ws.onDispose();
    final resumeUri = await awaitNewSocket(firstHandlers);
    expect(isResumeUri(resumeUri), isTrue, reason: 'cycle 1 must be a resume');

    // A server that no longer has the session answers the resume with the Leave alone and closes
    // the socket. The resume used to wait for the reconnect response until its timeout, 10
    // seconds by default.
    final resumeHandlers = ws.handlers;
    final sinceLeave = Stopwatch()..start();
    ws.onData(
      lk_rtc.SignalResponse(
        leave: lk_rtc.LeaveRequest(
          action: lk_rtc.LeaveRequest_Action.RECONNECT,
          reason: lk_models.DisconnectReason.STATE_MISMATCH,
        ),
      ).writeToBuffer(),
    );
    ws.onDispose();

    final restartUri = await awaitNewSocket(resumeHandlers);
    await cancel();

    expect(isResumeUri(restartUri), isFalse, reason: 'the next attempt must re-join');
    expect(sinceLeave.elapsed, lessThan(const Duration(seconds: 2)));
    expect(roomEvents.whereType<RoomReconnectedEvent>(), isEmpty, reason: 'the resume must not be reported done');
  });

  test('a RECONNECT leave arriving mid-restart is not lost', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);

    // Cycle 1: a full reconnect, answered with a JoinResponse.
    final firstHandlers = ws.handlers;
    container.engine.setFullReconnectOnNext(true);
    ws.onDispose();
    final joinUri = await awaitNewSocket(firstHandlers);
    expect(isResumeUri(joinUri), isFalse, reason: 'cycle 1 must be a re-join');

    // The node we are joining asks for another full reconnect before the join
    // completes. restartConnection used to reset the flag after joining, which
    // erased this request.
    ws.onData(
      lk_rtc.SignalResponse(
        leave: lk_rtc.LeaveRequest(
          action: lk_rtc.LeaveRequest_Action.RECONNECT,
          reason: lk_models.DisconnectReason.STATE_MISMATCH,
        ),
      ).writeToBuffer(),
    );

    final joinHandlers = ws.handlers;
    await container.answerJoin();
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));

    // Cycle 2: the leave-driven full reconnect must still run.
    final secondJoinUri = await awaitNewSocket(joinHandlers);
    await cancel();

    expect(isResumeUri(secondJoinUri), isFalse, reason: 'cycle 2 must be a re-join too');
    expect(roomEvents.whereType<RoomReconnectingEvent>(), hasLength(2));
  });

  test('a signal drop during the resume is retried instead of reported as success', () async {
    final roomEvents = <RoomEvent>[];
    final cancel = room.events.listen(roomEvents.add);

    final firstHandlers = ws.handlers;
    ws.onDispose();
    await awaitNewSocket(firstHandlers);

    // The server answers the resume and the socket dies right behind it, before
    // the peer connection work finishes. The attempt must not end in
    // RoomReconnectedEvent with a dead signal connection.
    final resumeHandlers = ws.handlers;
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    ws.onDispose();

    final retryUri = await awaitNewSocket(resumeHandlers);
    expect(isResumeUri(retryUri), isTrue, reason: 'a severed signal is retried as a resume');
    expect(
      roomEvents.whereType<RoomReconnectedEvent>(),
      isEmpty,
      reason: 'the attempt with the dead socket must not be reported as a success',
    );

    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    await cancel();

    expect(roomEvents.whereType<RoomReconnectedEvent>(), hasLength(1));
  });

  test('repeated severed resumes count towards the retry limit', () async {
    final attempts = <int>[];
    final cancel = room.events.listen((event) {
      if (event is RoomAttemptReconnectEvent) attempts.add(event.attempt);
    });

    // Every resume opens its socket, gets its ReconnectResponse and then loses
    // the socket before the attempt completes. The socket connect used to reset
    // the attempt counter, so each failure scheduled "attempt 2" again and the
    // retry limit was never reached.
    var handlers = ws.handlers;
    ws.onDispose();
    for (var i = 0; i < 3; i++) {
      await awaitNewSocket(handlers, maxWaitMs: 6000);
      handlers = ws.handlers;
      ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
      ws.onDispose();
      // let the attempt reach its final check, fail and schedule the retry
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    // Leave the engine in a clean state: answer the fourth attempt properly.
    await awaitNewSocket(handlers, maxWaitMs: 6000);
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    await cancel();

    // Each failure schedules twice (the socket close and the retry), so look at
    // the distinct attempt numbers: they must climb, not repeat.
    expect(attempts.where((a) => a > 1).toSet().toList(), [
      2,
      3,
      4,
    ], reason: 'every failed attempt must advance the counter');
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a successful resume leaves no full-reconnect state behind', () async {
    final previousHandlers = ws.handlers;
    ws.onDispose();
    await awaitNewSocket(previousHandlers);
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));

    expect(container.engine.fullReconnectOnNext, isFalse);
    expect(container.engine.isFullReconnectInProgress, isFalse);
  });
}
