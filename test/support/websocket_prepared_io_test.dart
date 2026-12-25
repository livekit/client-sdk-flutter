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
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:livekit_client/livekit_client.dart' show ConnectOptions, Room, RoomOptions;
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/options.dart';
import 'package:livekit_client/src/support/http_client.dart';
import 'package:livekit_client/src/support/websocket.dart';
import 'package:livekit_client/src/support/websocket/io.dart';
import 'test_certificates.dart';

const _noOptions = NetworkOptions();
final _defaultOpener = openPreparedConnection;

void main() {
  setUpAll(() => io.SecurityContext.defaultContext.setTrustedCertificatesBytes(ascii.encode(localhostCertificatePem)));
  tearDown(() => openPreparedConnection = _defaultOpener);

  test('socket opens over the prepared connection', () async {
    final server = await _SignalServer.start();

    await prepareSignalConnection(server.httpUri, _noOptions);
    await server.accepted(1);
    final first = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(first.dispose);
    expect(server.firstBytes[0], startsWith('GET /rtc '));
    expect(server.connections, 1);

    await prepareSignalConnection(server.httpUri, _noOptions);
    await server.accepted(2);
    final second = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(second.dispose);
    final message = server.messages.first;
    first.send([1, 2, 3]);

    expect(await message.timeout(const Duration(seconds: 5)), [1, 2, 3]);
    expect(server.firstBytes[1], startsWith('GET /rtc '));
    expect(server.connections, 2);
  });

  test('a server message in the same read as the 101 is delivered once', () async {
    final server = await _SignalServer.start(upgrade: _upgradeAndSend([7, 8, 9]));
    final received = <List<int>>[];

    await prepareSignalConnection(server.httpUri, _noOptions);
    await server.accepted(1);
    final ws = await LiveKitWebSocket.connect(
      server.wsUri,
      options: WebSocketEventHandlers(onData: (data) => received.add(data as List<int>)),
    );
    addTearDown(ws.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(received, [
      [7, 8, 9],
    ]);
    expect(server.connections, 1);
  });

  test('socket to another endpoint leaves the prepared connection', () async {
    final prepared = await _SignalServer.start();
    final other = await _SignalServer.start();

    await prepareSignalConnection(prepared.httpUri, _noOptions);
    final otherWs = await LiveKitWebSocket.connect(other.wsUri);
    addTearDown(otherWs.dispose);
    final ws = await LiveKitWebSocket.connect(prepared.wsUri);
    addTearDown(ws.dispose);

    expect(other.connections, 1);
    expect(prepared.firstBytes, [startsWith('GET /rtc ')]);
  });

  test('a second prepare closes the first connection', () async {
    final server = await _SignalServer.start();

    await prepareSignalConnection(server.httpUri, _noOptions);
    await prepareSignalConnection(server.httpUri, _noOptions);
    await server.firstConnectionDone;
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.requests, ['GET']);
    expect(server.connections, 2);
  });

  test('back-to-back prepares while the first TCP attempt is pending raise no error', () async {
    final hold = Completer<void>();
    var calls = 0;
    openPreparedConnection = (host, port) async {
      if (calls++ == 0) await hold.future;
      return io.Socket.startConnect(host, port);
    };
    final server = await _SignalServer.start();

    final older = prepareSignalConnection(server.httpUri, _noOptions);
    await prepareSignalConnection(server.httpUri, _noOptions);
    hold.complete();
    await older;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final before = server.connections;
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.requests, ['GET']);
    expect(server.connections, before);
  });

  test('a TCP connection that opens after its prepare was discarded is closed before TLS', () async {
    final peer = await io.ServerSocket.bind('127.0.0.1', 0);
    addTearDown(peer.close);
    final peerSaw = Completer<List<int>>();
    peer.listen((socket) {
      final bytes = <int>[];
      socket.listen(bytes.addAll, onDone: () => peerSaw.complete(bytes));
    });
    final hold = Completer<void>();
    var calls = 0;
    openPreparedConnection = (host, port) async {
      if (calls++ > 0) return _defaultOpener(host, port);
      final opening = await io.Socket.startConnect('127.0.0.1', peer.port);
      return io.ConnectionTask.fromSocket(opening.socket.then((s) => hold.future.then((_) => s)), opening.cancel);
    };
    final server = await _SignalServer.start();

    final older = prepareSignalConnection(server.httpUri, _noOptions);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await prepareSignalConnection(server.httpUri, _noOptions);
    hold.complete();
    await older;

    expect(await peerSaw.future.timeout(const Duration(seconds: 5)), isEmpty);
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);
    expect(server.firstBytes, [startsWith('GET /rtc ')]);
  });

  test('an unprepared connect still uses the WebSocket client that dart:io cached', () async {
    final server = await _SignalServer.start();
    final wsUri = server.wsUri.toString();

    // A fresh isolate: its default trust does not include the test certificate.
    await Isolate.run<void>(() async {
      await io.HttpOverrides.runWithHttpOverrides(
        () async => (await io.WebSocket.connect(wsUri)).close(),
        _TrustTestCertificate(),
      );
      final ws = await LiveKitWebSocket.connect(Uri.parse(wsUri));
      await ws.dispose();
    });

    expect(server.requests, ['GET', 'GET']);
  });

  test('a connect that can be cancelled keeps the trust of the WebSocket client that dart:io cached', () async {
    final server = await _SignalServer.start();
    final wsUri = server.wsUri.toString();

    // A fresh isolate: its default trust does not include the test certificate, which only the client dart:io
    // cached inside the scoped override trusts. The dial's own client fails the handshake, and sends no request.
    await Isolate.run<void>(() async {
      await io.HttpOverrides.runWithHttpOverrides(
        () async => (await io.WebSocket.connect(wsUri)).close(),
        _TrustTestCertificate(),
      );
      final ws = await LiveKitWebSocket.connect(
        Uri.parse(wsUri),
        options: WebSocketEventHandlers(cancel: Completer<void>().future),
      );
      await ws.dispose();
    });

    expect(server.requests, ['GET', 'GET']);
  });

  test('a cancel leaves a dial with HttpOverrides in play to the client they create', () async {
    final held = Completer<void>();
    final server = await _SignalServer.start(tls: false, upgrade: (_) => held.future);
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });

    final cancel = Completer<void>();
    await io.HttpOverrides.runWithHttpOverrides(() async {
      // Such a client can have a list of proxies: closing it would start the dial to the next one.
      unawaited(
        LiveKitWebSocket.connect(
          server.wsUri,
          options: WebSocketEventHandlers(cancel: cancel.future),
        ).then((ws) => ws.dispose(), onError: (_) => false),
      );
      await server.accepted(1);
      cancel.complete();
    }, _PlainOverrides());

    await expectLater(
      server.firstConnectionDone.timeout(const Duration(milliseconds: 500)),
      throwsA(isA<TimeoutException>()),
      reason: 'the cancel closed a client that HttpOverrides created',
    );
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

    await prepareSignalConnection(server.httpUri, _noOptions);
    await server.firstConnectionDone;
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.connections, 2);
  });

  test('a connection the device slept past its lifetime is not taken', () async {
    // The stopwatch and the expiry timer can stop during sleep, while the wall clock moves on.
    var now = DateTime.now();
    preparedConnectionClock = () => now;
    addTearDown(() => preparedConnectionClock = DateTime.now);
    final server = await _SignalServer.start();

    await prepareSignalConnection(server.httpUri, _noOptions);
    await server.accepted(1);
    now = now.add(const Duration(minutes: 5));
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.connections, 2);
  });

  test('a connection that the device slept past its lifetime during TLS is closed', () async {
    var now = DateTime.now();
    preparedConnectionClock = () => now;
    addTearDown(() => preparedConnectionClock = DateTime.now);
    openPreparedConnection = (host, port) async {
      final opening = await io.Socket.startConnect(host, port);
      final tcp = opening.socket.then((socket) {
        // The device sleeps once TCP is up, while the TLS handshake runs.
        scheduleMicrotask(() => now = now.add(const Duration(minutes: 5)));
        return socket;
      });
      return io.ConnectionTask.fromSocket(tcp, opening.cancel);
    };
    final server = await _SignalServer.start();

    await prepareSignalConnection(server.httpUri, _noOptions);

    await server.firstConnectionDone;
  });

  test('no TLS handshake starts on a connection that the device slept past its lifetime', () async {
    final peer = await io.ServerSocket.bind('127.0.0.1', 0);
    addTearDown(peer.close);
    final peerSaw = Completer<List<int>>();
    peer.listen((socket) {
      final bytes = <int>[];
      socket.listen(bytes.addAll, onDone: () => peerSaw.complete(bytes));
    });
    var now = DateTime.now();
    preparedConnectionClock = () => now;
    addTearDown(() => preparedConnectionClock = DateTime.now);
    openPreparedConnection = (host, port) {
      // The device sleeps while the TCP connection opens.
      now = now.add(const Duration(minutes: 5));
      return io.Socket.startConnect('127.0.0.1', peer.port);
    };

    await prepareSignalConnection(Uri.parse('https://127.0.0.1:${peer.port}/'), _noOptions);

    // A ClientHello would be the first bytes.
    expect(await peerSaw.future.timeout(const Duration(seconds: 5)), isEmpty);
  });

  test('connect while the prepare is still opening uses its own connection', () async {
    final hold = Completer<void>();
    openPreparedConnection = (host, port) async {
      await hold.future;
      return io.Socket.startConnect(host, port);
    };
    final server = await _SignalServer.start();

    final prepare = prepareSignalConnection(server.httpUri, _noOptions);
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);
    hold.complete();
    await prepare;

    expect(server.firstBytes, [startsWith('GET /rtc ')]);
  });

  test('a stalled TLS handshake ends the prepare and blocks further handshakes', () async {
    preparedConnectionLifetime = const Duration(milliseconds: 50);
    addTearDown(() => preparedConnectionLifetime = const Duration(seconds: 30));
    final peer = await io.ServerSocket.bind('127.0.0.1', 0);
    final held = <io.Socket>[];
    peer.listen(held.add);
    addTearDown(() async {
      for (final socket in held) {
        socket.destroy();
      }
      await peer.close();
      // let the stalled handshake fail, so later tests can prepare again
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    final stalled = Uri.parse('https://127.0.0.1:${peer.port}/');

    await prepareSignalConnection(stalled, _noOptions).timeout(const Duration(seconds: 2));
    await prepareSignalConnection(stalled, _noOptions).timeout(const Duration(seconds: 2));

    expect(held, hasLength(1));
  });

  test('plain ws is not prepared', () async {
    final server = await _SignalServer.start(tls: false);

    await prepareSignalConnection(server.httpUri, _noOptions);
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.requests, ['HEAD', 'GET']);
    expect(server.connections, 2);
  });

  test('certificate pinning skips the hand-off', () async {
    final server = await _SignalServer.start();
    final pinned = NetworkOptions(
      certificatePinning: CertificatePinningOptions(
        rules: [
          CertificatePinningRule(
            hosts: const ['127.0.0.1'],
            trustedCertificates: [CertificateBytes.pem(ascii.encode(localhostCertificatePem))],
          ),
        ],
      ),
    );

    final appUserAgent = io.WebSocket.userAgent;
    io.WebSocket.userAgent = 'set by the app';
    addTearDown(() => io.WebSocket.userAgent = appUserAgent);

    await prepareSignalConnection(server.httpUri, pinned);
    final ws = await LiveKitWebSocket.connect(server.wsUri, networkOptions: pinned);
    addTearDown(ws.dispose);

    expect(server.requests, ['HEAD', 'GET']);
    expect(server.connections, 2);
    expect(server.userAgents.last, io.HttpClient().userAgent);
  });

  test('a prepare under HttpOverrides is not handed off', () async {
    final server = await _SignalServer.start();

    await io.HttpOverrides.runZoned(() => prepareSignalConnection(server.httpUri, _noOptions));
    final ws = await LiveKitWebSocket.connect(server.wsUri);
    addTearDown(ws.dispose);

    expect(server.requests, ['HEAD', 'GET']);
    expect(server.connections, 2);
  });

  test('a connect under IOOverrides does not take the prepared connection', () async {
    final server = await _SignalServer.start();

    await prepareSignalConnection(server.httpUri, _noOptions);
    final ws = await io.IOOverrides.runZoned(() => LiveKitWebSocket.connect(server.wsUri));
    addTearDown(ws.dispose);

    await server.firstConnectionDone;
    expect(server.requests, ['GET']);
    expect(server.connections, 2);
  });

  test('a redirect after the hand-off is checked as on a fresh connection', () async {
    final server = await _SignalServer.start(
      upgrade: (request) => request.response.redirect(Uri.parse('ftp://127.0.0.1/rtc')),
    );
    Future<Object?> connectError() =>
        LiveKitWebSocket.connect(server.wsUri).then<Object?>((_) => null, onError: (Object e) => e);

    final fresh = await connectError();
    await prepareSignalConnection(server.httpUri, _noOptions);
    await server.accepted(2);
    final prepared = await connectError();

    expect((prepared as WebSocketException).error.runtimeType, (fresh as WebSocketException).error.runtimeType);
    expect(server.firstBytes[1], startsWith('GET /rtc '));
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

      await prepareSignalConnection(server.httpUri, _noOptions);
      await server.accepted(1);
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

  group('Cloud prepares', () {
    late Map<String, Completer<void>> heldLookups;
    late List<String> opened;

    setUp(() {
      heldLookups = {};
      opened = [];
      sdkHttpClientFactoryForTesting = (_) => MockClient((request) async {
        final project = request.url.host.split('.').first;
        await heldLookups.remove(project)?.future;
        return http.Response(
          jsonEncode({
            'regions': [
              {'region': project, 'url': 'wss://$project-region.livekit.cloud', 'distance': '1'},
            ],
          }),
          200,
        );
      });
      openPreparedConnection = (host, port) async {
        opened.add(host);
        throw const io.SocketException('not opened in this test');
      };
    });
    tearDown(() => sdkHttpClientFactoryForTesting = null);

    test('a region lookup that ends after a newer prepare in another Room keeps its region', () async {
      final olderLookup = heldLookups['a'] = Completer<void>();
      final dialed = <Uri>[];
      final roomA = _recordingRoom(dialed);

      final older = roomA.prepareConnection('wss://a.livekit.cloud', 'token');
      await Room().prepareConnection('wss://b.livekit.cloud', 'token');
      olderLookup.complete();
      await older;
      await roomA.connect('wss://a.livekit.cloud', 'token').then((_) {}, onError: (_) {});

      expect(opened, ['b-region.livekit.cloud']);
      expect(dialed.first.host, 'a-region.livekit.cloud');
    });

    for (final (first, refresh) in [
      ('wss://a.livekit.cloud', 'wss://a.livekit.cloud'),
      ('wss://a.livekit.cloud', 'wss://a.livekit.cloud/'),
      ('wss://a.livekit.cloud/', 'wss://a.livekit.cloud//'),
      ('https://a.livekit.cloud', 'wss://a.livekit.cloud'),
    ]) {
      test('a connect during a refresh lookup spelled $refresh after $first uses the kept region', () async {
        final dialed = <Uri>[];
        final room = _recordingRoom(dialed);

        await room.prepareConnection(first, 'token');
        final lookup = heldLookups['a'] = Completer<void>();
        final prepare = room.prepareConnection(refresh, 'token');
        await room.connect(refresh, 'token').then((_) {}, onError: (_) {});
        lookup.complete();
        await prepare;

        expect(dialed.first.host, 'a-region.livekit.cloud');
      });
    }

    test('a connect during a new project lookup does not use the old region', () async {
      final dialed = <Uri>[];
      final room = _recordingRoom(dialed);

      await room.prepareConnection('wss://a.livekit.cloud', 'token');
      final lookup = heldLookups['b'] = Completer<void>();
      final prepare = room.prepareConnection('wss://b.livekit.cloud', 'token');
      await room.connect('wss://b.livekit.cloud', 'token').then((_) {}, onError: (_) {});
      lookup.complete();
      await prepare;

      expect(dialed.first.host, 'b.livekit.cloud');
    });
  });
}

class _TrustTestCertificate extends io.HttpOverrides {
  @override
  io.HttpClient createHttpClient(io.SecurityContext? context) => super.createHttpClient(
    io.SecurityContext(withTrustedRoots: false)..setTrustedCertificatesBytes(ascii.encode(localhostCertificatePem)),
  );
}

class _PlainOverrides extends io.HttpOverrides {}

// A Room whose signal connects record their URL and fail.
Room _recordingRoom(List<Uri> dialed) => Room(
  engine: Engine(
    connectOptions: const ConnectOptions(),
    roomOptions: const RoomOptions(),
    signalClient: SignalClient((uri, {options, headers, networkOptions}) async {
      dialed.add(uri);
      throw const WebSocketException('refused in this test');
    }),
  ),
);

// Answers the upgrade and sends one binary message in the same write.
Future<void> Function(io.HttpRequest) _upgradeAndSend(List<int> message) => (request) async {
  final key = request.headers.value('Sec-WebSocket-Key')!;
  final accept = base64.encode(sha1.convert(utf8.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11')).bytes);
  final socket = await request.response.detachSocket(writeHeaders: false);
  socket.add([
    ...utf8.encode(
      'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
      'Sec-WebSocket-Accept: $accept\r\n\r\n',
    ),
    0x82,
    message.length,
    ...message,
  ]);
};

// Accepts TLS (or plain TCP) connections, counts them, and forwards each one to
// a plain HttpServer.
class _SignalServer {
  final int _port;
  final bool _tls;
  final Future<void> Function() _closeFront;
  final io.HttpServer _back;
  final requests = <String>[];
  final userAgents = <String?>[];
  final firstBytes = <String>[];
  final _messages = StreamController<List<int>>.broadcast();
  final _sockets = <io.Socket>[];
  final _firstDone = Completer<void>();
  int connections = 0;

  _SignalServer._(this._port, this._tls, this._closeFront, this._back);

  static Future<_SignalServer> start({
    bool tls = true,
    void Function(io.Socket client)? onFirstAccept,
    Future<void> Function(io.HttpRequest request)? upgrade,
  }) async {
    final context = io.SecurityContext()
      ..useCertificateChainBytes(ascii.encode(localhostCertificatePem))
      ..usePrivateKeyBytes(ascii.encode(localhostPrivateKeyPem));
    final Stream<io.Socket> front;
    final int port;
    final Future<void> Function() closeFront;
    if (tls) {
      final socket = await io.SecureServerSocket.bind('127.0.0.1', 0, context);
      (front, port, closeFront) = (socket, socket.port, socket.close);
    } else {
      final socket = await io.ServerSocket.bind('127.0.0.1', 0);
      (front, port, closeFront) = (socket, socket.port, socket.close);
    }
    final server = _SignalServer._(port, tls, closeFront, await io.HttpServer.bind('127.0.0.1', 0));
    addTearDown(server.close);
    server._back.listen((request) async {
      server.requests.add(request.method);
      server.userAgents.add(request.headers.value('user-agent'));
      if (request.method != 'GET') {
        await request.response.close();
      } else if (upgrade != null) {
        await upgrade(request);
      } else {
        final ws = await io.WebSocketTransformer.upgrade(request);
        ws.listen((data) => server._messages.add(data as List<int>));
      }
    });
    front.listen(
      (client) async {
        final index = server.connections++;
        server._sockets.add(client);
        server.firstBytes.add('');
        final back = await io.Socket.connect('127.0.0.1', server._back.port);
        server._sockets.add(back);
        back.listen(client.add, onDone: client.destroy, onError: (_) => client.destroy());
        client.listen(
          (data) {
            if (server.firstBytes[index].isEmpty) server.firstBytes[index] = latin1.decode(data);
            back.add(data);
          },
          onDone: () {
            back.destroy();
            if (index == 0 && !server._firstDone.isCompleted) server._firstDone.complete();
          },
          onError: (_) => back.destroy(),
        );
        if (index == 0) onFirstAccept?.call(client);
      },
      onError: (_) {},
    );
    return server;
  }

  /// Completes when the client closes the first connection it opened.
  Future<void> get firstConnectionDone => _firstDone.future.timeout(const Duration(seconds: 5));

  /// Completes once [count] connections were accepted.
  Future<void> accepted(int count) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (connections < count) {
      if (DateTime.now().isAfter(deadline)) throw TimeoutException('$connections of $count connections');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Stream<List<int>> get messages => _messages.stream;
  Uri get httpUri => Uri.parse('${_tls ? 'https' : 'http'}://127.0.0.1:$_port/');
  Uri get wsUri => Uri.parse('${_tls ? 'wss' : 'ws'}://127.0.0.1:$_port/rtc');

  Future<void> close() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _closeFront();
    await _back.close(force: true);
  }
}
