// Copyright 2024 LiveKit, Inc.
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

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:protobuf/protobuf.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/http_client.dart';
import 'package:livekit_client/src/support/websocket.dart';
import '../mock/test_data.dart';
import '../mock/websocket_mock.dart';

void main() {
  const connectOptions = ConnectOptions();
  const roomOptions = RoomOptions();

  late SignalClient client;
  late MockWebSocketConnector connector;
  setUp(() async {
    connector = MockWebSocketConnector();
    client = SignalClient(connector.connect);
  });

  group('connection', () {
    test('connect', () async {
      expect(
        client.events.streamCtrl.stream,
        emitsInOrder(<Matcher>[
          predicate<SignalConnectingEvent>((event) => true),
          predicate<SignalConnectedEvent>((event) => true),
        ]),
      );
      await client.connect(
        exampleUri,
        token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
      );
    });

    test('reconnect', () async {
      expect(
        client.events.streamCtrl.stream,
        emitsInOrder(<Matcher>[
          predicate<SignalReconnectingEvent>((event) => true),
          predicate<SignalConnectedEvent>((event) => true),
        ]),
      );
      await client.connect(
        exampleUri,
        token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
        reconnect: true,
      );
    });
  });

  group('messaging', () {
    test('join', () async {
      await client.connect(
        exampleUri,
        token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
      );
      expect(client.events.streamCtrl.stream, emits(isA<SignalJoinResponseEvent>()));
      connector.handlers?.onData!(joinResponse.writeToBuffer());
    });
  });

  group('ping', () {
    bool sentPing(List<int> data) {
      final req = lk_rtc.SignalRequest.fromBuffer(data);
      return req.hasPing() || req.hasPingReq();
    }

    test('restarts on the new socket after a resume and times out without a pong', () async {
      await client.connect(exampleUri, token, connectOptions: connectOptions, roomOptions: roomOptions);
      final join = joinResponse.deepCopy()
        ..join.pingInterval = 1
        ..join.pingTimeout = 2;
      connector.onData(join.writeToBuffer());

      await client.connect(
        exampleUri,
        token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
        reconnect: true,
      );
      final resumed = connector.sockets.last;
      final disconnected = client.events.streamCtrl.stream.firstWhere((e) => e is SignalDisconnectedEvent);
      connector.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());

      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(resumed.sent.where(sentPing), isNotEmpty, reason: 'pings are sent on the resumed socket');

      // No pong comes back, so the ping timeout reports the socket as lost.
      await disconnected.timeout(const Duration(seconds: 2));
    });

    testWidgets('resume keeps pings disabled when the latest join omits ping settings', (tester) async {
      addTearDown(client.dispose);
      Future<void> connect({bool reconnect = false}) => client.connect(
        exampleUri,
        token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
        reconnect: reconnect,
      );

      await connect();
      final firstJoin = joinResponse.deepCopy()
        ..join.pingInterval = 1
        ..join.pingTimeout = 2;
      connector.onData(firstJoin.writeToBuffer());

      await connect();
      connector.onData(joinResponse.writeToBuffer());
      await connect(reconnect: true);
      connector.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());

      await tester.pump(const Duration(seconds: 3));
      expect(connector.sockets.last.sent.where(sentPing), isEmpty);
      expect(client.connectionState, ConnectionState.connected);
    });

    test('a join with a zero ping interval keeps pings disabled, also after a resume', () async {
      await client.connect(exampleUri, token, connectOptions: connectOptions, roomOptions: roomOptions);
      final join = joinResponse.deepCopy()
        ..join.pingInterval = 0
        ..join.pingTimeout = 2;
      connector.onData(join.writeToBuffer());
      await client.connect(
        exampleUri,
        token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
        reconnect: true,
      );
      connector.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());

      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(connector.sockets.expand((socket) => socket.sent).where(sentPing), isEmpty);
      expect(client.connectionState, ConnectionState.connected);
    });
  });

  group('connectivity', () {
    test('connects even when checkConnectivity reports none', () async {
      final connectivity = _FakeConnectivity([ConnectivityResult.none]);
      final client = SignalClient(connector.connect, connectivity: connectivity);
      addTearDown(() async {
        await client.dispose();
        await connectivity.close();
      });

      await client.connect(
        exampleUri,
        token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
      );

      expect(client.connectionState, ConnectionState.connected);
      expect(connector.sockets, hasLength(1));
    });

    test('only emits SignalConnectivityChangedEvent when connectivity actually changes', () async {
      final connectivity = _FakeConnectivity([ConnectivityResult.wifi]);
      final client = SignalClient(connector.connect, connectivity: connectivity);
      final events = <SignalConnectivityChangedEvent>[];
      final listener = client.createListener()..on<SignalConnectivityChangedEvent>(events.add);
      addTearDown(() async {
        await listener.dispose();
        await client.dispose();
        await connectivity.close();
      });

      await client.connect(
        exampleUri,
        token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
      );

      // Equal sets (same elements, any order) should not emit.
      connectivity.emit([ConnectivityResult.wifi]);
      await Future<void>.delayed(Duration.zero);
      expect(events, isEmpty);

      // Actual change should emit, but reordering the same interfaces should not.
      connectivity.emit([ConnectivityResult.wifi, ConnectivityResult.vpn]);
      connectivity.emit([ConnectivityResult.vpn, ConnectivityResult.wifi]);
      connectivity.emit([ConnectivityResult.none]);
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(2));
      expect(events[0].oldState, [ConnectivityResult.wifi]);
      expect(events[0].state, [ConnectivityResult.wifi, ConnectivityResult.vpn]);
      expect(events[1].oldState, [ConnectivityResult.wifi, ConnectivityResult.vpn]);
      expect(events[1].state, [ConnectivityResult.none]);
    });

    test('reuses the connectivity subscription across reconnects', () async {
      final connectivity = _FakeConnectivity([ConnectivityResult.wifi]);
      final client = SignalClient(connector.connect, connectivity: connectivity);
      addTearDown(() async {
        await client.dispose();
        await connectivity.close();
      });

      await client.connect(
        exampleUri,
        token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
      );
      await client.connect(
        exampleUri,
        token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
        reconnect: true,
      );

      expect(connectivity.listenCount, 1);
      expect(connectivity.cancelCount, 0);
    });

    test('preserves dial error and closes http client when validate times out', () async {
      final connectivity = _FakeConnectivity([ConnectivityResult.none]);
      final httpClient = _HangingHttpClient();
      sdkHttpClientFactoryForTesting = (_) => httpClient;
      connector.connectError = WebSocketException('dial failed');
      final client = SignalClient(connector.connect, connectivity: connectivity);
      addTearDown(() async {
        sdkHttpClientFactoryForTesting = null;
        await client.dispose();
        await connectivity.close();
      });

      await expectLater(
        client.connect(
          exampleUri,
          token,
          connectOptions: const ConnectOptions(
            timeouts: Timeouts(
              connection: Duration(milliseconds: 50),
              debounce: Duration(milliseconds: 20),
              publish: Duration(seconds: 10),
              subscribe: Duration(seconds: 10),
              peerConnection: Duration(seconds: 10),
              iceRestart: Duration(seconds: 10),
            ),
          ),
          roomOptions: roomOptions,
        ),
        throwsA(isA<WebSocketException>()),
      );
      expect(httpClient.closed, isTrue);
    });
  });
}

class _HangingHttpClient extends http.BaseClient {
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => Completer<http.StreamedResponse>().future;

  @override
  void close() {
    closed = true;
    super.close();
  }
}

class _FakeConnectivity implements Connectivity {
  _FakeConnectivity(this.current) {
    _controller = StreamController<List<ConnectivityResult>>.broadcast(
      onListen: () => listenCount++,
      onCancel: () => cancelCount++,
    );
  }

  List<ConnectivityResult> current;
  late final StreamController<List<ConnectivityResult>> _controller;
  int listenCount = 0;
  int cancelCount = 0;

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => List<ConnectivityResult>.from(current);

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged => _controller.stream;

  void emit(List<ConnectivityResult> next) {
    current = next;
    _controller.add(List<ConnectivityResult>.from(next));
  }

  Future<void> close() => _controller.close();
}

final lk_rtc.SignalResponse joinResponse = lk_rtc.SignalResponse(
  join: lk_rtc.JoinResponse(
    room: lk_models.Room(
      name: 'room_name',
      sid: 'room_sid',
    ),
    participant: localParticipantData,
    subscriberPrimary: true,
    serverVersion: '99.999',
    serverInfo: lk_models.ServerInfo(
      version: '1.8.0',
    ),
  ),
);

final lk_rtc.SignalResponse offerResponse = lk_rtc.SignalResponse(
  offer: lk_rtc.SessionDescription(
    sdp: 'remote_offer',
    type: 'offer',
  ),
);

final lk_rtc.SignalResponse participantJoinResponse = lk_rtc.SignalResponse(
  update: lk_rtc.ParticipantUpdate(
    participants: [remoteParticipantData],
  ),
);

final lk_rtc.SignalResponse participantDisconnectResponse = lk_rtc.SignalResponse(
  update: lk_rtc.ParticipantUpdate(
    participants: [
      remoteParticipantData.deepCopy()..state = lk_models.ParticipantInfo_State.DISCONNECTED,
    ],
  ),
);
final lk_rtc.SignalResponse participantMetadataChangedResponse = lk_rtc.SignalResponse(
  update: lk_rtc.ParticipantUpdate(
    participants: [
      remoteParticipantData.deepCopy()..metadata = 'metadata_changed',
    ],
  ),
);

final lk_rtc.SignalResponse roomUpdateResponse = lk_rtc.SignalResponse(
  roomUpdate: lk_rtc.RoomUpdate(
    room: lk_models.Room(
      metadata: 'changed_metadata',
    ),
  ),
);

final lk_rtc.SignalResponse connectionQualityResponse = lk_rtc.SignalResponse(
  connectionQuality: lk_rtc.ConnectionQualityUpdate(
    updates: [
      lk_rtc.ConnectionQualityInfo(
        participantSid: localParticipantData.sid,
        quality: lk_models.ConnectionQuality.EXCELLENT,
      ),
    ],
  ),
);

final lk_rtc.SignalResponse activeSpeakerResponse = lk_rtc.SignalResponse(
  speakersChanged: lk_rtc.SpeakersChanged(
    speakers: [remoteSpeakerInfo],
  ),
);
final lk_rtc.SignalResponse leaveResponse = lk_rtc.SignalResponse(leave: lk_rtc.LeaveRequest());
const exampleUri = 'ws://www.example.com';
const token = 'token';
