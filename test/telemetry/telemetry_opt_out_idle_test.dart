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

/// An idle isolate (no call) stops serving at its next poll after another isolate opted the process
/// out: the poll timer is not rearmed. Its own process: the opt-out is process-wide.
@TestOn('vm')
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/ffi/ffi_io.dart' as ffi;
import 'package:livekit_client/src/telemetry/telemetry_io.dart' show telemetryCapturing;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('an idle isolate stops at its next poll', () async {
    final room = Room();
    if (room.telemetry == null) {
      markTestSkipped('no native library');
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 200)); // the first poll ran
    expect(telemetryCapturing, isTrue);
    // The core's process-wide flag, set without this isolate's Dart state hearing of it: what an
    // opt-out in another isolate looks like from here. Nothing else happens until the next poll.
    ffi.telemetryDisable();
    expect(telemetryCapturing, isTrue, reason: 'nothing noticed yet');
    for (var i = 0; i < 80 && telemetryCapturing; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(telemetryCapturing, isFalse, reason: 'the next poll (at most 5 s idle) stops serving');
    await room.dispose();
  });
}
