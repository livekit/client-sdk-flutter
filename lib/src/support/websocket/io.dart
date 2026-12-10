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
import 'dart:io' as io;

import 'package:meta/meta.dart';

import '../../exceptions.dart';
import '../../extensions.dart';
import '../../logger.dart';
import '../../options.dart';
import '../http_client/io.dart';
import '../websocket.dart';

/// How long a prepared connection waits for a socket to take it.
@visibleForTesting
Duration preparedConnectionLifetime = const Duration(seconds: 30);

// One slot per process: a newer prepare replaces the older one.
({String key, CertificatePinningOptions? pinning, io.HttpClient client})? _prepared;

String _connectionKey(Uri uri) {
  final secure = uri.scheme == 'https' || uri.scheme == 'wss';
  return '${secure ? 'tls' : 'tcp'}:${uri.host.toLowerCase()}:${uri.hasPort ? uri.port : (secure ? 443 : 80)}';
}

// The HEAD leaves its keep-alive connection idle in the client's pool. The
// next socket to the same scheme, host and port takes the client, and the pool
// sends the upgrade on that connection. The pool drops an idle connection that
// the peer closes, that receives bytes, or that outlives the idle timeout.
Future<void> lkPrepareConnection(Uri uri, NetworkOptions networkOptions) async {
  _prepared?.client.close(force: true);
  final client = createSdkIoHttpClient(networkOptions)
    ..idleTimeout = preparedConnectionLifetime
    ..userAgent = io.WebSocket.userAgent;
  final prepared = (
    key: _connectionKey(uri),
    pinning: networkOptions.certificatePinning,
    client: client,
  );
  _prepared = prepared;
  try {
    final response = await (await client.openUrl('HEAD', uri)).close();
    await response.drain<void>();
  } catch (_) {
    if (identical(_prepared, prepared)) _prepared = null;
    client.close(force: true);
    rethrow;
  }
}

io.HttpClient? _takePreparedClient(Uri uri, NetworkOptions networkOptions) {
  final prepared = _prepared;
  if (prepared == null ||
      prepared.key != _connectionKey(uri) ||
      !identical(prepared.pinning, networkOptions.certificatePinning)) {
    return null;
  }
  _prepared = null;
  return prepared.client;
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
      customClient?.close();
    }
  }
}
