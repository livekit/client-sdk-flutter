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

@TestOn('vm')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/support/sdk_logger.dart' show telemetryLogBodyKey;
import '../mock/datachannel_mock.dart';
import '../mock/e2e_container.dart';

void main() {
  test('unsupported and unknown channels keep their app warnings; only unknown labels are exported', () async {
    hierarchicalLoggingEnabled = true;
    final level = logger.level;
    logger.level = Level.ALL;
    addTearDown(() => logger.level = level);
    final records = <LogRecord>[];
    final listening = logger.onRecord.listen(records.add);
    addTearDown(listening.cancel);
    final container = E2EContainer();
    addTearDown(container.dispose);
    await container.connectRoom(singlePeerConnection: false); // the server opens channels on the subscriber
    records.clear(); // the labels the connect opened

    container.engine.subscriber!.pc.onDataChannel!(MockDataChannel(76, '_reliable'));
    container.engine.subscriber!.pc.onDataChannel!(MockDataChannel(77, '_lossy'));
    container.engine.subscriber!.pc.onDataChannel!(MockDataChannel(78, '_data_track'));
    container.engine.subscriber!.pc.onDataChannel!(MockDataChannel(79, 'remote-label'));
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final labels = records.where((r) => r.message.contains('DC label')).toList();
    expect(labels.map((r) => (r.level, r.message)), [
      (Level.FINE, 'Server opened DC label: _reliable'),
      (Level.FINE, 'Server opened DC label: _lossy'),
      (Level.WARNING, 'Unknown DC label: _data_track'),
      (Level.WARNING, 'Unknown DC label: remote-label'),
    ]);
    expect(labels.last.zone?[telemetryLogBodyKey], 'Unknown DC label');
  });
}
