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

// When the network returns after a loss, the room resumes at once instead of waiting for the
// connection from before the loss to fail. The SDK reads connectivity from connectivity_plus, which
// does not run in unit tests, so these tests emit the signal client's connectivity event directly.

@Timeout(Duration(seconds: 10))
library;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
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

  void reportConnectivity(List<ConnectivityResult> oldState, List<ConnectivityResult> state) {
    container.client.events.emit(SignalConnectivityChangedEvent(oldState: oldState, state: state));
  }

  void reportLoss() => reportConnectivity([ConnectivityResult.wifi], [ConnectivityResult.none]);
  void reportReturn() => reportConnectivity([ConnectivityResult.none], [ConnectivityResult.wifi]);

  /// Spin until the SDK opens a new signal socket, returning its URI.
  Future<Uri> awaitNewSocket(Object? previousHandlers, {int maxWaitMs = 2000}) async {
    for (var i = 0; i < maxWaitMs ~/ 10 && identical(ws.handlers, previousHandlers); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(identical(ws.handlers, previousHandlers), isFalse, reason: 'SDK never re-opened the signal connection');
    return ws.uri!;
  }

  test('connectivity that returns after a loss resumes the session', () async {
    final sid = room.localParticipant!.sid;
    final previous = ws.handlers;

    reportLoss();
    reportReturn();

    final uri = await awaitNewSocket(previous);
    expect(uri.queryParameters['reconnect'], '1', reason: 'the return must start a resume');
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 2));

    expect(room.connectionState, ConnectionState.connected);
    expect(room.localParticipant!.sid, sid, reason: 'a resume keeps the participant');
  });

  test('connectivity reported without a loss starts no resume', () async {
    final sockets = ws.sockets.length;

    // The first report after a connect, or a change of interface, follows no loss.
    reportConnectivity([ConnectivityResult.wifi], [ConnectivityResult.wifi]);
    reportConnectivity([ConnectivityResult.wifi], [ConnectivityResult.mobile]);
    await Future<void>.delayed(const Duration(milliseconds: 300));

    expect(ws.sockets.length, sockets, reason: 'the SDK opened another socket');
  });

  test('connectivity that returns during a reconnect starts no second attempt', () async {
    final attempts = <int>[];
    final cancel = room.events.listen((event) {
      if (event is RoomAttemptReconnectEvent) attempts.add(event.attempt);
    });

    // The signal connection drops and a resume is under way.
    final previous = ws.handlers;
    ws.onDispose();
    await awaitNewSocket(previous);
    final sockets = ws.sockets.length;

    reportLoss();
    reportReturn();
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await cancel();

    expect(ws.sockets.length, sockets, reason: 'the return started another attempt');
    expect(attempts, [1]);
  });

  test('a loss before a disconnect does not resume the next connection', () async {
    reportLoss();
    await room.disconnect();
    await container.connectRoom();
    final sockets = ws.sockets.length;

    reportReturn();
    await Future<void>.delayed(const Duration(milliseconds: 300));

    expect(ws.sockets.length, sockets, reason: 'a loss from the old connection resumed the new one');
  });
}
