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

/// An SDK warning after another isolate opted the process out stops this isolate's capture instead
/// of being formatted and filed. Its own process: the opt-out is process-wide.
@TestOn('vm')
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/ffi/ffi_io.dart' as ffi;
import 'package:livekit_client/src/support/sdk_logger.dart' show sdkWarningListen;
import 'package:livekit_client/src/telemetry/telemetry_io.dart' show telemetryCapturing;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a warning after an opt-out elsewhere stops capture', () async {
    final room = Room();
    if (room.telemetry == null) {
      markTestSkipped('no native library');
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 200)); // the first poll ran
    expect(telemetryCapturing, isTrue);
    // The core's process-wide flag, set without this isolate's Dart state hearing of it: what an
    // opt-out in another isolate looks like from here.
    ffi.telemetryDisable();
    expect(telemetryCapturing, isTrue, reason: 'nothing noticed yet');
    logger.warning('a warning after the opt-out');
    await Future<void>.delayed(Duration.zero);
    expect(telemetryCapturing, isFalse, reason: 'the warning is the next step');
    expect(sdkWarningListen, isNull, reason: 'a later clear of the listeners subscribes nothing again');
    await room.dispose();
  });
}
