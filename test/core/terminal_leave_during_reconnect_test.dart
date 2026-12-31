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

// A server Leave that ends the session reaches the app as RoomDisconnectedEvent
// even while a full reconnect is running, and a full reconnect attempt that
// fails and is retried still does not.

@Timeout(Duration(seconds: 10))
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/websocket.dart';
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;
  late MockWebSocketConnector ws;

  setUp(() {
    resetMockDataChannels();
    container = E2EContainer();
    room = container.room;
    ws = container.wsConnector;
  });

  tearDown(() async {
    await container.dispose();
  });

  void sendLeave(lk_rtc.LeaveRequest_Action action, lk_models.DisconnectReason reason) {
    ws.onData(
      lk_rtc.SignalResponse(
        leave: lk_rtc.LeaveRequest(action: action, reason: reason),
      ).writeToBuffer(),
    );
  }

  Future<void> waitForNewSignalConnection(WebSocketEventHandlers? previous) async {
    for (var i = 0; i < 300 && identical(ws.handlers, previous); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(identical(ws.handlers, previous), isFalse, reason: 'SDK never re-opened the signal connection');
  }

  /// Starts a full reconnect and returns once it has opened its new signal
  /// connection and waits for the JoinResponse.
  Future<void> startFullReconnect() async {
    final previous = ws.handlers;
    sendLeave(lk_rtc.LeaveRequest_Action.RECONNECT, lk_models.DisconnectReason.SERVER_SHUTDOWN);
    await waitForNewSignalConnection(previous);
    expect(container.engine.isFullReconnectInProgress, isTrue);
  }

  const terminalReasons = {
    lk_models.DisconnectReason.ROOM_DELETED: DisconnectReason.roomDeleted,
    lk_models.DisconnectReason.PARTICIPANT_REMOVED: DisconnectReason.participantRemoved,
    lk_models.DisconnectReason.DUPLICATE_IDENTITY: DisconnectReason.duplicateIdentity,
  };

  for (final MapEntry(key: serverReason, value: expected) in terminalReasons.entries) {
    test('Leave{DISCONNECT, $serverReason} during a full reconnect emits RoomDisconnectedEvent', () async {
      await container.connectRoom();
      final roomEvents = <RoomEvent>[];
      final sub = room.events.listen(roomEvents.add);

      await startFullReconnect();
      final newSocket = ws.handlers;
      sendLeave(lk_rtc.LeaveRequest_Action.DISCONNECT, serverReason);

      final event = await room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
      // Give a reconnect that was not stopped time to open another socket.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await sub();

      expect(event.reason, expected);
      expect(roomEvents.whereType<RoomDisconnectedEvent>(), hasLength(1));
      expect(roomEvents.whereType<RoomReconnectedEvent>(), isEmpty);
      expect(container.engine.isClosed, isTrue);
      expect(room.connectionState, ConnectionState.disconnected);
      expect(identical(ws.handlers, newSocket), isTrue, reason: 'the engine reconnected after a terminal leave');
    });
  }

  test('a full reconnect attempt that fails does not emit RoomDisconnectedEvent', () async {
    // The full reconnect's first join times out quickly, the retry succeeds.
    await container.connectRoom(
      connectOptions: ConnectOptions(
        timeouts: Timeouts(
          connection: const Duration(milliseconds: 500),
          debounce: Timeouts.defaultTimeouts.debounce,
          publish: Timeouts.defaultTimeouts.publish,
          subscribe: Timeouts.defaultTimeouts.subscribe,
          peerConnection: Timeouts.defaultTimeouts.peerConnection,
          iceRestart: Timeouts.defaultTimeouts.iceRestart,
        ),
      ),
    );
    final roomEvents = <RoomEvent>[];
    final sub = room.events.listen(roomEvents.add);

    await startFullReconnect();
    final unanswered = ws.handlers;

    await waitForNewSignalConnection(unanswered);
    await container.answerJoin();
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    await sub();

    expect(roomEvents.whereType<RoomAttemptReconnectEvent>().length, greaterThanOrEqualTo(2));
    expect(roomEvents.whereType<RoomDisconnectedEvent>(), isEmpty);
    expect(container.engine.isClosed, isFalse);
    expect(room.connectionState, ConnectionState.connected);
  });
}
