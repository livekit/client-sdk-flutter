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

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../../exceptions.dart';
import '../../extensions.dart';
import '../../logger.dart';
import '../../options.dart';
import '../http_client.dart';
import '../http_client/io.dart';
import '../websocket.dart';

/// How long a prepared connection waits for a socket to take it.
@visibleForTesting
Duration preparedConnectionLifetime = const Duration(seconds: 30);

/// Reads the wall clock that bounds the age of a prepared connection.
@visibleForTesting
DateTime Function() preparedConnectionClock = DateTime.now;

/// Opens the TCP connection under a prepared connection.
@visibleForTesting
Future<io.ConnectionTask<io.Socket>> Function(String host, int port) openPreparedConnection = io.Socket.startConnect;

// Uri.port is 0 for wss without a port.
int _portOf(Uri uri) => uri.hasPort ? uri.port : 443;

String _keyOf(Uri uri) => '${uri.host}:${_portOf(uri)}';

// A connection that skips HttpClient's own dial must be one that an
// HttpClient built in this zone would dial directly: TLS, no pinning, no proxy
// and no overrides.
bool _canHandOff(Uri uri, NetworkOptions networkOptions) =>
    (uri.scheme == 'https' || uri.scheme == 'wss') &&
    !(networkOptions.certificatePinning?.isEnabled ?? false) &&
    io.HttpOverrides.current == null &&
    io.IOOverrides.current == null &&
    io.HttpClient.findProxyFromEnvironment(uri.replace(scheme: 'https')) == 'DIRECT';

// One slot per isolate: a newer prepare discards the older one.
_PreparedConnection? _prepared;

// dart:io cannot abort a TLS handshake once TCP is up, so no prepare starts a
// handshake while an earlier one is unfinished.
bool _handshaking = false;

class _PreparedConnection {
  final String key;
  final Stopwatch age = Stopwatch()..start();
  final DateTime preparedAt = preparedConnectionClock();
  final discarded = Completer<void>();
  Timer? expiry;
  io.Socket? socket;
  // The pending read. Set only once the connection can be taken.
  StreamSubscription<Uint8List>? read;

  _PreparedConnection(this.key);

  // The stopwatch and the expiry timer can stop while the device sleeps, and the wall clock
  // does not. A wall clock set back can lag instead, so either clock past the lifetime expires
  // the connection.
  bool get expired =>
      age.elapsed >= preparedConnectionLifetime ||
      preparedConnectionClock().difference(preparedAt) >= preparedConnectionLifetime;

  void discard() {
    if (identical(_prepared, this)) _prepared = null;
    if (!discarded.isCompleted) discarded.complete();
    expiry?.cancel();
    unawaited(read?.cancel());
    socket?.destroy();
  }
}

// Opens the TCP and TLS connection that the next signal socket to the same
// host and port takes. Until then one read stays pending: any byte, error or
// close discards the connection, so a socket never upgrades over a connection
// that the server already wrote to.
Future<void> lkPrepareConnection(Uri uri, NetworkOptions networkOptions, int ticket) async {
  if (!isLatestSignalPrepare(ticket)) return;
  _prepared?.discard();
  if (!_canHandOff(uri, networkOptions)) {
    // Not handed off: warm DNS and TLS only.
    await sdkHttpHead(uri, networkOptions: networkOptions);
    return;
  }
  if (_handshaking) return;
  final prepared = _prepared = _PreparedConnection(_keyOf(uri));
  prepared.expiry = Timer(preparedConnectionLifetime, prepared.discard);
  try {
    final opening = await openPreparedConnection(uri.host, _portOf(uri));
    final tls = opening.socket.then<io.Socket?>((tcp) async {
      // Discarded, expired while the device slept, or another handshake started while TCP was
      // opening. A handshake cannot be aborted, so none starts on a connection already of no use.
      if (!identical(_prepared, prepared) || _handshaking || prepared.expired) {
        tcp.destroy();
        return null;
      }
      _handshaking = true;
      try {
        return await io.SecureSocket.secure(tcp, host: uri.host);
      } finally {
        // Also when secure throws before it returns a future, or no prepare could start again.
        _handshaking = false;
      }
    });
    // Once discarded, cancel the TCP attempt and close a socket that still arrives.
    unawaited(
      prepared.discarded.future.then((_) {
        opening.cancel();
        return tls.then((socket) => socket?.destroy(), onError: (_) {});
      }),
    );
    final socket = await Future.any([tls, prepared.discarded.future.then((_) => null)]);
    // The expiry timer can be late after the device slept through the opening, so check here too.
    if (socket == null || !identical(_prepared, prepared) || prepared.expired) return prepared.discard();
    prepared
      ..socket = socket
      ..read = socket.listen(
        (_) => prepared.discard(),
        onError: (_) => prepared.discard(),
        onDone: prepared.discard,
      );
  } catch (_) {
    final current = identical(_prepared, prepared);
    prepared.discard();
    if (current) rethrow;
  }
}

// The prepared connection for [uri], as a client whose first dial returns it.
// The caller closes the client, then calls release, which closes the
// connection when the client never took it.
({io.HttpClient client, void Function() release})? _takePrepared(Uri uri, NetworkOptions networkOptions) {
  final prepared = _prepared;
  if (prepared == null || prepared.key != _keyOf(uri)) return null;
  final socket = prepared.socket;
  final read = prepared.read;
  if (socket == null || read == null || prepared.expired || !_canHandOff(uri, networkOptions)) {
    prepared.discard();
    return null;
  }
  final client = io.HttpClient()..userAgent = io.WebSocket.userAgent;
  _prepared = null;
  prepared.expiry?.cancel();
  final handedOff = _HandedOffSocket(socket, read);
  var taken = false;
  client.connectionFactory = (url, proxyHost, proxyPort) {
    if (!taken && proxyHost == null) {
      taken = true;
      // Later requests, such as a redirect, go through HttpClient's own checks.
      client.connectionFactory = null;
      return Future.value(io.ConnectionTask.fromSocket(Future<io.Socket>.value(handedOff), handedOff.destroy));
    }
    // HttpClient keeps this factory for the prepared host and port: dial as it does.
    return proxyHost != null
        ? io.Socket.startConnect(proxyHost, proxyPort!)
        : io.SecureSocket.startConnect(url.host, url.port);
  };
  return (
    client: client,
    release: () {
      if (!taken) handedOff.destroy();
    },
  );
}

// The prepared socket, with the bytes after the take routed from its pending read.
class _HandedOffSocket extends StreamView<Uint8List> implements io.Socket {
  final io.Socket _socket;

  _HandedOffSocket(this._socket, StreamSubscription<Uint8List> read) : super(_continue(read));

  static Stream<Uint8List> _continue(StreamSubscription<Uint8List> read) {
    read.pause();
    late final StreamController<Uint8List> controller;
    controller = StreamController<Uint8List>(
      sync: true,
      onListen: () => read
        ..onData(controller.add)
        ..onError(controller.addError)
        ..onDone(controller.close)
        ..resume(),
      onPause: read.pause,
      onResume: read.resume,
      onCancel: read.cancel,
    );
    return controller.stream;
  }

  @override
  io.InternetAddress get address => _socket.address;
  @override
  int get port => _socket.port;
  @override
  io.InternetAddress get remoteAddress => _socket.remoteAddress;
  @override
  int get remotePort => _socket.remotePort;
  @override
  bool setOption(io.SocketOption option, bool enabled) => _socket.setOption(option, enabled);
  @override
  Uint8List getRawOption(io.RawSocketOption option) => _socket.getRawOption(option);
  @override
  void setRawOption(io.RawSocketOption option) => _socket.setRawOption(option);
  @override
  void destroy() => _socket.destroy();
  @override
  Encoding get encoding => _socket.encoding;
  @override
  set encoding(Encoding value) => _socket.encoding = value;
  @override
  void add(List<int> data) => _socket.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) => _socket.addError(error, stackTrace);
  @override
  Future addStream(Stream<List<int>> stream) => _socket.addStream(stream);
  @override
  Future close() => _socket.close();
  @override
  Future get done => _socket.done;
  @override
  Future flush() => _socket.flush();
  @override
  void write(Object? object) => _socket.write(object);
  @override
  void writeAll(Iterable objects, [String separator = '']) => _socket.writeAll(objects, separator);
  @override
  void writeln([Object? object = '']) => _socket.writeln(object);
  @override
  void writeCharCode(int charCode) => _socket.writeCharCode(charCode);
}

Future<LiveKitWebSocketIO> lkWebSocketConnect(
  Uri uri, {
  WebSocketEventHandlers? options,
  Map<String, String>? headers,
  NetworkOptions? networkOptions = const NetworkOptions(),
}) => LiveKitWebSocketIO.connect(uri, options: options, headers: headers, networkOptions: networkOptions);

class LiveKitWebSocketIO extends LiveKitWebSocket {
  final io.WebSocket _ws;
  final WebSocketEventHandlers? options;
  late final StreamSubscription _subscription;

  LiveKitWebSocketIO._(
    this._ws, [
    this.options,
  ]) {
    _subscription = _ws.listen(
      (dynamic data) {
        if (isDisposed) {
          logger.warning('$objectId already disposed, ignoring received data.');
          return;
        }
        options?.onData?.call(data);
      },
      onDone: () async {
        await _subscription.cancel();
        options?.onDispose?.call();
      },
    );

    onDispose(() async {
      if (_ws.readyState != io.WebSocket.closed) {
        await _ws.close();
      }
    });
  }

  @override
  void send(List<int> data) {
    if (_ws.readyState != io.WebSocket.open) {
      logger.fine('[$objectId] Socket not open (state: ${_ws.readyState})');
      return;
    }

    try {
      _ws.add(data);
    } catch (e) {
      logger.fine('[$objectId] send did throw $e');
    }
  }

  static Future<LiveKitWebSocketIO> connect(
    Uri uri, {
    WebSocketEventHandlers? options,
    Map<String, String>? headers,
    NetworkOptions? networkOptions = const NetworkOptions(),
  }) async {
    logger.fine('[WebSocketIO] Connecting(uri: ${uri.toString()})...');
    final resolvedNetworkOptions = networkOptions ?? const NetworkOptions();
    final useCustomClient = resolvedNetworkOptions.certificatePinning?.isEnabled ?? false;
    final prepared = _takePrepared(uri, resolvedNetworkOptions);
    // A dial that can be given up is stopped by closing its client, which must then be the dial's own: closing
    // dart:io's cached client would close every connection of the isolate. Not with HttpOverrides in play: a client
    // they create can have a list of proxies, and HttpClient tries the next one when the dial to the first is closed.
    final cancel = io.HttpOverrides.current == null ? options?.cancel : null;
    final ownClient = cancel != null && prepared == null && !useCustomClient;
    final customClient =
        prepared?.client ??
        (useCustomClient
            ? createSdkIoHttpClient(resolvedNetworkOptions)
            : ownClient
            ? (io.HttpClient()..userAgent = io.WebSocket.userAgent)
            : null);
    var cancelled = false;
    if (cancel != null && customClient != null) {
      // Stops the TCP connect, the TLS handshake or the wait for the upgrade, whichever is in flight. The upgraded
      // socket is no longer the client's, so a cancel that comes after it does not close it.
      unawaited(
        cancel.then((_) {
          cancelled = true;
          customClient.close(force: true);
        }),
      );
    }
    try {
      io.WebSocket ws;
      try {
        ws = await io.WebSocket.connect(uri.toString(), headers: headers, customClient: customClient);
      } on io.TlsException catch (error) {
        // dart:io's cached client can trust more than a new one: once created inside a scoped HttpOverrides, it
        // keeps the trust of that scope, a private CA for example. A dial its own client failed for that reason
        // goes through the cached client, as it did before it had one. Never one that was given up.
        if (!ownClient || cancelled) rethrow;
        logger.fine('[WebSocketIO] TLS failed on its own client ($error), dialing with the cached client');
        ws = await io.WebSocket.connect(uri.toString(), headers: headers);
      }
      logger.fine('[WebSocketIO] Connected');
      return LiveKitWebSocketIO._(ws, options);
    } on CertificatePinningException {
      rethrow;
    } catch (err) {
      logger.severe('[WebSocketIO] did throw $err');
      throw WebSocketException('Failed to connect', err);
    } finally {
      customClient?.close(force: prepared != null);
      prepared?.release();
    }
  }
}
