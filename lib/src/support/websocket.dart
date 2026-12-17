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

import '../options.dart';
import '../support/disposable.dart';
import 'websocket/io.dart' if (dart.library.js_interop) 'websocket/web.dart';

class WebSocketException implements Exception {
  final String message;
  final dynamic error;
  const WebSocketException(this.message, [this.error]);
}

typedef WebSocketOnData = Function(dynamic data);
typedef WebSocketOnError = Function(dynamic error);
typedef WebSocketOnDispose = Function();

class WebSocketEventHandlers {
  final WebSocketOnData? onData;
  final WebSocketOnError? onError;
  final WebSocketOnDispose? onDispose;

  /// Completes when the SDK gives up on the connect, at its timeout. A connector stops the dial
  /// if it is still in flight, so its join cannot reach the server after the next one.
  final Future<void>? cancel;

  const WebSocketEventHandlers({
    this.onData,
    this.onError,
    this.onDispose,
    this.cancel,
  });
}

typedef WebSocketConnector =
    Future<LiveKitWebSocket> Function(
      Uri uri, {
      WebSocketEventHandlers? options,
      Map<String, String>? headers,
      NetworkOptions? networkOptions,
    });

int _latestPrepare = 0;

/// Starts a prepare. Of the prepares in this isolate, only the one that
/// started last opens a connection.
int startSignalPrepare() => ++_latestPrepare;

bool isLatestSignalPrepare(int ticket) => ticket == _latestPrepare;

/// Opens the TLS connection that the next signal socket to the same host and
/// port takes, so that socket sends its upgrade without a TCP or TLS
/// handshake. On web, and where the connection cannot be handed off, it only
/// warms the DNS and TLS caches.
Future<void> prepareSignalConnection(Uri uri, NetworkOptions networkOptions, {int? ticket}) =>
    lkPrepareConnection(uri, networkOptions, ticket ?? startSignalPrepare());

abstract class LiveKitWebSocket extends Disposable {
  void send(List<int> data);

  static Future<LiveKitWebSocket> connect(
    Uri uri, {
    WebSocketEventHandlers? options,
    Map<String, String>? headers,
    NetworkOptions? networkOptions = const NetworkOptions(),
  }) => lkWebSocketConnect(uri, options: options, headers: headers, networkOptions: networkOptions);
}
