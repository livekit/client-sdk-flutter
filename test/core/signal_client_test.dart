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

import 'package:flutter_test/flutter_test.dart';
import 'package:protobuf/protobuf.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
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
