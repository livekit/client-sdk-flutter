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
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:livekit_client/livekit_client.dart' show Room;
import 'package:livekit_client/src/options.dart';
import 'package:livekit_client/src/support/http_client.dart';
import 'package:livekit_client/src/support/websocket.dart';
import 'package:livekit_client/src/support/websocket/io.dart';

const _noOptions = NetworkOptions();
final _defaultOpener = openPreparedConnection;

void main() {
  test('socket opens over the prepared connection', () async {
    final server = await _SignalServer.start();
    addTearDown(server.close);

    await prepareSignalConnection(server.httpUri, _noOptions);
    final first = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(first.dispose);
    expect(server.requests, ['GET']);
    expect(server.connections, 1);

    await prepareSignalConnection(server.httpUri, _noOptions);
    final second = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(second.dispose);
    final message = server.messages.first;
    first.send([1, 2, 3]);

    expect(await message.timeout(const Duration(seconds: 5)), [1, 2, 3]);
    expect(server.requests, ['GET', 'GET']);
    expect(server.connections, 2);
  });

  test('socket to another endpoint leaves the prepared connection', () async {
    final prepared = await _SignalServer.start();
    final other = await _SignalServer.start();
    addTearDown(prepared.close);
    addTearDown(other.close);

    await prepareSignalConnection(prepared.httpUri, _noOptions);
    final otherWs = await LiveKitWebSocket.connect(other.wsUri);
    addTearDown(otherWs.dispose);
    final ws = await LiveKitWebSocket.connect(prepared.wsUri);
    addTearDown(ws.dispose);

    expect(other.connections, 1);
    expect(prepared.requests, ['GET']);
    expect(prepared.connections, 1);
  });

  test('a second prepare closes the first connection', () async {
    final server = await _SignalServer.start();
    addTearDown(server.close);

    await prepareSignalConnection(server.httpUri, _noOptions);
    await prepareSignalConnection(server.httpUri, _noOptions);
    await server.firstConnectionDone;
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.requests, ['GET']);
    expect(server.connections, 2);
  });

  final earlyServerWrites = <String, void Function(io.Socket client)>{
    'a close': (client) => client.destroy(),
    'one byte': (client) => client.add([0x78]),
    'a valid partial response': (client) => client.add(utf8.encode('HTTP/1.1 101 Switching')),
    'a complete response': (client) => client.add(utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n')),
  };
  earlyServerWrites.forEach((name, write) {
    test('$name before the take discards the prepared connection', () async {
      final server = await _SignalServer.start(onFirstAccept: write);
      addTearDown(server.close);

      await prepareSignalConnection(server.httpUri, _noOptions);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final ws = await LiveKitWebSocket.connect(server.wsUri);
      addTearDown(ws.dispose);

      expect(server.requests, ['GET']);
      expect(server.connections, 2);
    });
  });

  test('expired connection is closed and not taken', () async {
    preparedConnectionLifetime = const Duration(milliseconds: 50);
    addTearDown(() => preparedConnectionLifetime = const Duration(seconds: 30));
    final server = await _SignalServer.start();
    addTearDown(server.close);

    await prepareSignalConnection(server.httpUri, _noOptions);
    await server.firstConnectionDone;
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.connections, 2);
  });

  test('connect while the prepare is still opening uses its own connection', () async {
    final hold = Completer<void>();
    openPreparedConnection = (host, port, tls) async {
      final opening = await io.Socket.startConnect(host, port);
      return io.ConnectionTask.fromSocket(opening.socket.then((s) => hold.future.then((_) => s)), opening.cancel);
    };
    addTearDown(() => openPreparedConnection = _defaultOpener);
    final server = await _SignalServer.start();
    addTearDown(server.close);

    final prepare = prepareSignalConnection(server.httpUri, _noOptions);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);
    hold.complete();
    await prepare;

    expect(server.requests, ['GET']);
    await server.firstConnectionDone;
    expect(server.connections, 2);
  });

  test('certificate pinning skips the hand-off', () async {
    final server = await _SignalServer.start();
    addTearDown(server.close);
    const pinned = NetworkOptions(
      certificatePinning: CertificatePinningOptions(
        rules: [
          CertificatePinningRule(hosts: ['127.0.0.1'], primaryPins: ['AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=']),
        ],
      ),
    );

    await prepareSignalConnection(server.httpUri, pinned);
    final ws = await LiveKitWebSocket.connect(server.wsUri, networkOptions: pinned);
    addTearDown(ws.dispose);

    expect(server.requests, ['HEAD', 'GET']);
    expect(server.connections, 2);
  });

  final upgradeFailures = <String, (Future<void> Function(io.HttpRequest), int?)>{
    'a dropped connection': (
      (request) async => (await request.response.detachSocket(writeHeaders: false)).destroy(),
      null,
    ),
    '401': ((request) => (request.response..statusCode = 401).close(), 401),
    '403': ((request) => (request.response..statusCode = 403).close(), 403),
  };
  upgradeFailures.forEach((name, failure) {
    final (upgrade, status) = failure;
    test('failure after the upgrade is sent is not retried: $name', () async {
      final server = await _SignalServer.start(upgrade: upgrade);
      addTearDown(server.close);

      await prepareSignalConnection(server.httpUri, _noOptions);
      final error = await LiveKitWebSocket.connect(server.wsUri).then<Object?>((_) => null, onError: (Object e) => e);

      expect(error, isA<WebSocketException>());
      if (status != null) {
        expect(((error as WebSocketException).error as io.WebSocketException).httpStatusCode, status);
      }
      expect(server.requests, ['GET']);
      expect(server.connections, 1);
      await server.firstConnectionDone;
    });
  });

  test('a Cloud prepare whose region lookup ends last is dropped', () async {
    final lookups = <Completer<http.Response>>[];
    sdkHttpClientFactoryForTesting = (_) => MockClient((request) {
      final lookup = Completer<http.Response>();
      lookups.add(lookup);
      return lookup.future;
    });
    addTearDown(() => sdkHttpClientFactoryForTesting = null);
    final opened = <String>[];
    openPreparedConnection = (host, port, tls) async {
      opened.add(host);
      throw const io.SocketException('not opened in this test');
    };
    addTearDown(() => openPreparedConnection = _defaultOpener);
    http.Response regions(String name) => http.Response(
      jsonEncode({
        'regions': [
          {'region': name, 'url': 'wss://$name.livekit.cloud', 'distance': '1'},
        ],
      }),
      200,
    );

    final room = Room();
    final older = room.prepareConnection('wss://project.livekit.cloud', 'token');
    final newer = room.prepareConnection('wss://project.livekit.cloud', 'token');
    await Future<void>.delayed(Duration.zero);
    expect(lookups, hasLength(2));
    lookups[1].complete(regions('newer'));
    await newer;
    lookups[0].complete(regions('older'));
    await older;

    expect(opened, ['newer.livekit.cloud']);
  });
}

// Counts the TCP connections it accepts and forwards each one to an HttpServer.
class _SignalServer {
  final io.ServerSocket _front;
  final io.HttpServer _back;
  final requests = <String>[];
  final _messages = StreamController<List<int>>.broadcast();
  final _sockets = <io.Socket>[];
  final _firstDone = Completer<void>();

  _SignalServer._(this._front, this._back);

  static Future<_SignalServer> start({
    void Function(io.Socket client)? onFirstAccept,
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
        final ws = await io.WebSocketTransformer.upgrade(request);
        ws.listen((data) => server._messages.add(data as List<int>));
      }
    });
    server._front.listen((client) async {
      final first = server._sockets.isEmpty;
      server._sockets.add(client);
      final back = await io.Socket.connect('127.0.0.1', server._back.port);
      server._sockets.add(back);
      back.listen(client.add, onDone: client.destroy, onError: (_) => client.destroy());
      client.listen(
        back.add,
        onDone: () {
          back.destroy();
          if (first && !server._firstDone.isCompleted) server._firstDone.complete();
        },
        onError: (_) => back.destroy(),
      );
      if (first) onFirstAccept?.call(client);
    });
    return server;
  }

  /// Completes when the client closes the first connection it opened.
  Future<void> get firstConnectionDone => _firstDone.future.timeout(const Duration(seconds: 5));
  Stream<List<int>> get messages => _messages.stream;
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
