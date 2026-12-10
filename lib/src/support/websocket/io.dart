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

/// Opens the prepared connection: TCP, and TLS when [tls] is true.
@visibleForTesting
Future<io.ConnectionTask<io.Socket>> Function(String host, int port, bool tls) openPreparedConnection = _open;

Future<io.ConnectionTask<io.Socket>> _open(String host, int port, bool tls) =>
    tls ? io.SecureSocket.startConnect(host, port) : io.Socket.startConnect(host, port);

bool _isTls(Uri uri) => uri.scheme == 'https' || uri.scheme == 'wss';

int _portOf(Uri uri) => uri.hasPort ? uri.port : (_isTls(uri) ? 443 : 80);

String _connectionKey(Uri uri) => '${_isTls(uri) ? 'tls' : 'tcp'}:${uri.host.toLowerCase()}:${_portOf(uri)}';

// One slot per isolate: a newer prepare discards the older one.
_PreparedConnection? _prepared;

class _PreparedConnection {
  final String key;
  final Stopwatch age = Stopwatch()..start();
  Timer? expiry;
  io.ConnectionTask<io.Socket>? opening;
  io.Socket? socket;
  // The pending read. Set only once the connection is ready to be taken.
  StreamSubscription<Uint8List>? read;

  _PreparedConnection(this.key);

  void discard() {
    if (identical(_prepared, this)) _prepared = null;
    expiry?.cancel();
    opening?.cancel();
    unawaited(read?.cancel());
    socket?.destroy();
  }
}

// Opens the TCP and TLS connection that the next signal socket to the same
// scheme, host and port takes. Until then one read stays pending: any byte,
// error or close discards the connection, so a socket never upgrades over a
// connection that the server already wrote to.
Future<void> lkPrepareConnection(Uri uri, NetworkOptions networkOptions) async {
  _prepared?.discard();
  final tls = _isTls(uri);
  final httpUri = uri.replace(scheme: tls ? 'https' : 'http');
  if ((networkOptions.certificatePinning?.isEnabled ?? false) ||
      io.HttpOverrides.current != null ||
      io.HttpClient.findProxyFromEnvironment(httpUri) != 'DIRECT') {
    // These connections are not handed off: warm DNS and TLS only.
    await sdkHttpHead(httpUri, networkOptions: networkOptions);
    return;
  }
  final prepared = _prepared = _PreparedConnection(_connectionKey(uri));
  prepared.expiry = Timer(preparedConnectionLifetime, prepared.discard);
  try {
    final opening = await openPreparedConnection(uri.host, _portOf(uri), tls);
    prepared.opening = opening;
    if (!identical(_prepared, prepared)) return opening.cancel();
    final socket = await opening.socket;
    prepared
      ..opening = null
      ..socket = socket;
    if (!identical(_prepared, prepared)) return socket.destroy();
    prepared.read = socket.listen(
      (_) => prepared.discard(),
      onError: (_) => prepared.discard(),
      onDone: prepared.discard,
    );
  } catch (_) {
    prepared.discard();
    rethrow;
  }
}

// Returns a client whose first connection is the prepared one, or null when
// there is none for [uri]. The caller closes the client.
io.HttpClient? _takePreparedClient(Uri uri, NetworkOptions networkOptions) {
  final prepared = _prepared;
  if (prepared == null || prepared.key != _connectionKey(uri)) return null;
  final socket = prepared.socket;
  final read = prepared.read;
  if (socket == null ||
      read == null ||
      prepared.age.elapsed >= preparedConnectionLifetime ||
      (networkOptions.certificatePinning?.isEnabled ?? false)) {
    prepared.discard();
    return null;
  }
  _prepared = null;
  prepared.expiry?.cancel();
  final handedOff = _HandedOffSocket(socket, read);
  var taken = false;
  return io.HttpClient()
    ..userAgent = io.WebSocket.userAgent
    ..connectionFactory = (url, proxyHost, proxyPort) {
      if (!taken) {
        taken = true;
        return Future.value(io.ConnectionTask.fromSocket(Future<io.Socket>.value(handedOff), handedOff.destroy));
      }
      // A second request, such as a redirect, opens its own connection.
      return proxyHost != null
          ? io.Socket.startConnect(proxyHost, proxyPort!)
          : _open(url.host, _portOf(url), _isTls(url));
    };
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
    final customClient =
        _takePreparedClient(uri, resolvedNetworkOptions) ??
        (useCustomClient ? createSdkIoHttpClient(resolvedNetworkOptions) : null);
    try {
      final ws = await io.WebSocket.connect(uri.toString(), headers: headers, customClient: customClient);
      logger.fine('[WebSocketIO] Connected');
      return LiveKitWebSocketIO._(ws, options);
    } on CertificatePinningException {
      rethrow;
    } catch (err) {
      logger.severe('[WebSocketIO] did throw $err');
      throw WebSocketException('Failed to connect', err);
    } finally {
      customClient?.close(force: true);
    }
  }
}
