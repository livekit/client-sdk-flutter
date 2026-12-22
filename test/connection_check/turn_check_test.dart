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

@Timeout(Duration(seconds: 10))
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/connection_check/checks/turn.dart';
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../core/signal_client_test.dart';
import '../mock/websocket_mock.dart';

class _RecordingRoom extends Room {
  ConnectOptions? lastConnectOptions;

  @override
  Future<void> connect(
    String url,
    String token, {
    ConnectOptions? connectOptions,
    @Deprecated('deprecated, please use roomOptions in Room constructor') RoomOptions? roomOptions,
    FastConnectOptions? fastConnectOptions,
  }) async {
    lastConnectOptions = connectOptions;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TURNCheck', () {
    test('joins signal on /rtc and preserves ConnectOptions for relay connect', () async {
      final connector = MockWebSocketConnector();
      final room = _RecordingRoom();
      const inputOptions = ConnectOptions(
        singlePeerConnection: true,
        dataStream: DataStreamOptions(maxPayloadByteLength: 1234),
      );
      final check = TURNCheck(
        exampleUri,
        token,
        options: CheckerOptions(connectOptions: inputOptions),
        room: room,
      );
      check.wsConnector = connector.connect;

      final resultFuture = check.run();
      while (connector.handlers == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final turnJoinResponse = lk_rtc.SignalResponse(
        join: lk_rtc.JoinResponse(
          iceServers: [
            lk_rtc.ICEServer(urls: ['turns:turn.example.com:443']),
          ],
        ),
      );
      connector.onData(turnJoinResponse.writeToBuffer());

      final info = await resultFuture;
      expect(info.status, CheckStatus.success);
      expect(connector.uri?.path, '/rtc');
      expect(room.lastConnectOptions?.singlePeerConnection, isTrue);
      expect(
        room.lastConnectOptions?.rtcConfiguration.iceTransportPolicy,
        RTCIceTransportPolicy.relay,
      );
      expect(room.lastConnectOptions?.dataStream.maxPayloadByteLength, 1234);

      await check.dispose();
      await room.dispose();
    });
  });
}
