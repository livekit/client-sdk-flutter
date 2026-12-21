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

@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/support/sdk_logger.dart' show telemetryLogBodyKey;
import 'package:livekit_client/src/support/websocket.dart';
import 'package:livekit_client/src/support/websocket/io.dart';

void main() {
  late List<LogRecord> records;

  setUp(() {
    hierarchicalLoggingEnabled = true;
    final level = logger.level;
    logger.level = Level.ALL;
    addTearDown(() => logger.level = level);
    records = [];
    final listening = logger.onRecord.listen(records.add);
    addTearDown(listening.cancel);
  });

  /// Connects a socket to a loopback server, starts closing it, and sends [sends] requests before
  /// the stream completes. Returns the send logs and what the server received.
  Future<(List<LogRecord>, List<Object?>)> sendWhileClosing(int sends) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final peer = Completer<WebSocket>();
    server.listen((request) async => peer.complete(await WebSocketTransformer.upgrade(request)));
    final done = Completer<void>();
    final socket = await LiveKitWebSocketIO.connect(
      Uri.parse('ws://127.0.0.1:${server.port}/rtc'),
      options: WebSocketEventHandlers(onDispose: done.complete),
    );
    final remote = await peer.future;
    final received = <Object?>[];
    remote.listen(received.add);

    final closing = socket.dispose();
    expect(done.isCompleted, isFalse, reason: 'the sends happen before onDone');
    records.clear();
    for (var i = 0; i < sends; i++) {
      socket.send([i]); // dropped; never throws to the caller
    }
    final logs = records.where((r) => r.message.contains('send did throw')).toList();
    await closing;
    await done.future.timeout(const Duration(seconds: 3));
    await remote.close();
    return (logs, received);
  }

  test('a socket that drops sends while closing warns once, then logs at fine', () async {
    final (logs, received) = await sendWhileClosing(3);

    expect(received, isEmpty, reason: 'the sends were dropped');
    expect(logs.map((r) => r.level), [Level.WARNING, Level.FINE, Level.FINE]);
    expect(logs.first.message, contains('Bad state: StreamSink is closed'));
    expect(logs.first.zone?[telemetryLogBodyKey], 'Signal socket dropped a send (StateError)');
  });

  test('each socket warns for its own first dropped send', () async {
    final (first, _) = await sendWhileClosing(2);
    final (second, _) = await sendWhileClosing(1);

    expect(first.map((r) => r.level), [Level.WARNING, Level.FINE]);
    expect(second.map((r) => r.level), [Level.WARNING]);
  });
}
