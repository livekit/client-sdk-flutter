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
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/connection_check/checks/websocket.dart';
import 'package:livekit_client/src/support/http_client.dart';
import 'package:livekit_client/src/support/websocket.dart';
import '../core/signal_client_test.dart';
import '../mock/websocket_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WebSocketCheck', () {
    tearDown(() => sdkHttpClientFactoryForTesting = null);

    test('succeeds when the server answers with a join response', () async {
      final connector = MockWebSocketConnector();
      final check = WebSocketCheck(exampleUri, token);
      check.wsConnector = connector.connect;

      final resultFuture = check.run();
      // wait for the check to open its (mock) socket, then reply with a join
      while (connector.handlers == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      connector.onData(joinResponse.writeToBuffer());

      final info = await resultFuture;
      expect(info.status, CheckStatus.success);
      expect(
        info.logs.map((log) => log.message),
        contains(contains('Connected to server, version 99.999')),
      );
      // ws:// scheme should produce an insecure-server warning
      expect(
        info.logs.where((log) => log.level == CheckLogLevel.warning),
        isNotEmpty,
      );
      await check.dispose();
    });

    test('fails when the socket cannot be opened', () async {
      final connector = MockWebSocketConnector();
      connector.connectError = WebSocketException('Failed to connect');
      final check = WebSocketCheck(exampleUri, token);
      check.wsConnector = connector.connect;

      final info = await check.run();
      expect(info.status, CheckStatus.failed);
      expect(
        info.logs.map((log) => log.message),
        contains(contains('Websocket connection could not be established')),
      );
      await check.dispose();
    });

    group('on a server without the single peer connection path', () {
      late MockWebSocketConnector connector;
      late WebSocketCheck check;
      final validatePaths = <String>[];

      setUp(() {
        validatePaths.clear();
        connector = MockWebSocketConnector()
          ..connectError = WebSocketException('Failed to connect')
          ..connectErrorOnce = true;
        check = WebSocketCheck(
          exampleUri,
          token,
          options: CheckerOptions(connectOptions: const ConnectOptions(singlePeerConnection: true)),
        );
        check.wsConnector = connector.connect;
      });

      tearDown(() => check.dispose());

      void answerValidate(int statusCode) {
        sdkHttpClientFactoryForTesting = (_) => MockClient((request) async {
          validatePaths.add(request.url.path);
          return http.Response('', statusCode);
        });
      }

      test('connects on /rtc when /rtc/v1 is not found', () async {
        answerValidate(404);

        final resultFuture = check.run();
        while (connector.handlers == null) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        connector.onData(joinResponse.writeToBuffer());

        final info = await resultFuture;
        expect(info.status, CheckStatus.success);
        expect(validatePaths, ['/rtc/v1/validate']);
        expect(connector.uri?.path, '/rtc');
        expect(
          info.logs.map((log) => log.message),
          contains(contains('Server does not support a single peer connection')),
        );
      });

      test('does not retry when /rtc/v1 rejects the token', () async {
        answerValidate(401);

        final info = await check.run();
        expect(info.status, CheckStatus.failed);
        expect(validatePaths, ['/rtc/v1/validate']);
        expect(connector.uri?.path, '/rtc/v1');
        expect(connector.sockets, isEmpty);
      });
    });
  });
}
