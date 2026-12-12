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

// A signal dial the SDK gave up on must not reach the server later: its join would replace the
// session of the next dial, and the server closes that one as a duplicate identity (#1219).

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/src/support/websocket.dart';
import 'package:livekit_client/src/support/websocket/io.dart';
import 'test_certificates.dart';

void main() {
  setUpAll(() => io.SecurityContext.defaultContext.setTrustedCertificatesBytes(ascii.encode(localhostCertificatePem)));

  for (final tls in [false, true]) {
    test(
      'a cancelled dial closes its connection while the server holds the upgrade${tls ? ', over TLS' : ''}',
      () async {
        final Stream<io.Socket> accepted;
        final int port;
        if (tls) {
          final context = io.SecurityContext()
            ..useCertificateChainBytes(ascii.encode(localhostCertificatePem))
            ..usePrivateKeyBytes(ascii.encode(localhostPrivateKeyPem));
          final server = await io.SecureServerSocket.bind('127.0.0.1', 0, context);
          addTearDown(server.close);
          (accepted, port) = (server, server.port);
        } else {
          final server = await io.ServerSocket.bind('127.0.0.1', 0);
          addTearDown(server.close);
          (accepted, port) = (server, server.port);
        }
        final requested = Completer<void>();
        final closed = Completer<void>();
        accepted.listen(
          (socket) {
            addTearDown(socket.destroy);
            // reads the upgrade request and never answers it
            socket.listen(
              (_) {
                if (!requested.isCompleted) requested.complete();
              },
              onDone: () {
                if (!closed.isCompleted) closed.complete();
                socket.destroy();
              },
              onError: (_) => socket.destroy(),
            );
          },
          onError: (_) {},
        );

        final cancel = Completer<void>();
        final dial = LiveKitWebSocketIO.connect(
          Uri.parse('${tls ? 'wss' : 'ws'}://127.0.0.1:$port/rtc'),
          options: WebSocketEventHandlers(cancel: cancel.future),
        ).then<Object?>((ws) => ws, onError: (Object error) => error);
        await requested.future.timeout(const Duration(seconds: 5));
        cancel.complete();

        await closed.future.timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail('the cancelled dial kept its connection to the server'),
        );
        expect(await dial.timeout(const Duration(seconds: 2)), isA<WebSocketException>());
      },
    );
  }

  test('a cancel after the socket opened leaves it open', () async {
    final server = await io.HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    final received = StreamController<Object?>();
    server.listen((request) async {
      final ws = await io.WebSocketTransformer.upgrade(request);
      ws.listen(received.add);
    });

    final cancel = Completer<void>();
    var closed = false;
    final ws = await LiveKitWebSocketIO.connect(
      Uri.parse('ws://127.0.0.1:${server.port}/rtc'),
      options: WebSocketEventHandlers(cancel: cancel.future, onDispose: () => closed = true),
    );
    addTearDown(ws.dispose);
    cancel.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    ws.send([1, 2, 3]);
    expect(await received.stream.first.timeout(const Duration(seconds: 2)), [1, 2, 3]);
    expect(closed, isFalse);
  });
}
