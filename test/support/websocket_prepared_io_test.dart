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

import 'dart:async';
import 'dart:io' as io;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/src/options.dart';
import 'package:livekit_client/src/support/websocket.dart';
import 'package:livekit_client/src/support/websocket/io.dart';

void main() {
  test('socket opens over the prepared connection', () async {
    final server = await _SignalServer.start();
    addTearDown(server.close);

    await prepareSignalConnection(server.httpUri, const NetworkOptions());
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.requests, ['HEAD', 'GET']);
    expect(server.connections, 1);
  });

  test('socket to another endpoint leaves the prepared connection', () async {
    final prepared = await _SignalServer.start();
    final other = await _SignalServer.start();
    addTearDown(prepared.close);
    addTearDown(other.close);

    await prepareSignalConnection(prepared.httpUri, const NetworkOptions());
    final otherWs = await LiveKitWebSocket.connect(other.wsUri);
    addTearDown(otherWs.dispose);
    final ws = await LiveKitWebSocket.connect(prepared.wsUri);
    addTearDown(ws.dispose);

    expect(other.connections, 1);
    expect(prepared.requests, ['HEAD', 'GET']);
    expect(prepared.connections, 1);
  });

  test('a second prepare closes the first connection', () async {
    final server = await _SignalServer.start();
    addTearDown(server.close);

    await prepareSignalConnection(server.httpUri, const NetworkOptions());
    await prepareSignalConnection(server.httpUri, const NetworkOptions());
    await server.firstConnectionDone;
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.requests, ['HEAD', 'HEAD', 'GET']);
    expect(server.connections, 2);
  });

  test('peer close before the take opens a new connection', () async {
    final server = await _SignalServer.start(afterFirstResponse: (client) => client.destroy());
    addTearDown(server.close);

    await prepareSignalConnection(server.httpUri, const NetworkOptions());
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.requests, ['HEAD', 'GET']);
    expect(server.connections, 2);
  });

  test('bytes before the take discard the prepared connection', () async {
    final server = await _SignalServer.start(afterFirstResponse: (client) => client.add([0x78]));
    addTearDown(server.close);

    await prepareSignalConnection(server.httpUri, const NetworkOptions());
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.requests, ['HEAD', 'GET']);
    expect(server.connections, 2);
  });

  test('expired connection is not taken', () async {
    preparedConnectionLifetime = const Duration(milliseconds: 50);
    addTearDown(() => preparedConnectionLifetime = const Duration(seconds: 30));
    final server = await _SignalServer.start();
    addTearDown(server.close);

    await prepareSignalConnection(server.httpUri, const NetworkOptions());
    await server.firstConnectionDone;
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.connections, 2);
  });

  for (final (name, upgrade) in <(String, Future<void> Function(io.HttpRequest))>[
    ('a dropped connection', (request) async => (await request.response.detachSocket(writeHeaders: false)).destroy()),
    ('401', (request) => (request.response..statusCode = 401).close()),
    ('403', (request) => (request.response..statusCode = 403).close()),
  ]) {
    test('failure after the upgrade is sent is not retried: $name', () async {
      final server = await _SignalServer.start(upgrade: upgrade);
      addTearDown(server.close);

      await prepareSignalConnection(server.httpUri, const NetworkOptions());
      await expectLater(LiveKitWebSocket.connect(server.wsUri), throwsA(isA<WebSocketException>()));

      expect(server.requests, ['HEAD', 'GET']);
      expect(server.connections, 1);
    });
  }
}

// Counts the TCP connections it accepts and forwards each one to an HttpServer.
class _SignalServer {
  final io.ServerSocket _front;
  final io.HttpServer _back;
  final requests = <String>[];
  final _sockets = <io.Socket>[];
  final _firstDone = Completer<void>();

  _SignalServer._(this._front, this._back);

  static Future<_SignalServer> start({
    void Function(io.Socket client)? afterFirstResponse,
    Future<void> Function(io.HttpRequest request)? upgrade,
  }) async {
    final server = _SignalServer._(
      await io.ServerSocket.bind('127.0.0.1', 0),
      await io.HttpServer.bind('127.0.0.1', 0),
    );
    server._back.listen((request) async {
      server.requests.add(request.method);
      if (request.method != 'GET') {
        await request.response.close();
      } else if (upgrade != null) {
        await upgrade(request);
      } else {
        unawaited((await io.WebSocketTransformer.upgrade(request)).drain<void>());
      }
    });
    server._front.listen((client) async {
      final first = server._sockets.isEmpty;
      server._sockets.add(client);
      final back = await io.Socket.connect('127.0.0.1', server._back.port);
      server._sockets.add(back);
      var responded = false;
      back.listen(
        (data) {
          client.add(data);
          if (first && !responded) {
            responded = true;
            afterFirstResponse?.call(client);
          }
        },
        onDone: client.destroy,
        onError: (_) => client.destroy(),
      );
      client.listen(
        back.add,
        onDone: () {
          back.destroy();
          if (first && !server._firstDone.isCompleted) server._firstDone.complete();
        },
        onError: (_) => back.destroy(),
      );
    });
    return server;
  }

  /// Completes when the client closes the first connection it opened.
  Future<void> get firstConnectionDone => _firstDone.future.timeout(const Duration(seconds: 5));
  int get connections => _sockets.length ~/ 2;
  Uri get httpUri => Uri.parse('http://127.0.0.1:${_front.port}/');
  Uri get wsUri => Uri.parse('ws://127.0.0.1:${_front.port}/rtc');

  Future<void> close() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _front.close();
    await _back.close(force: true);
  }
}
