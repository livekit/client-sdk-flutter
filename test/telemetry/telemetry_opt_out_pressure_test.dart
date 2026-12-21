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

/// A memory warning that discovers another isolate's opt-out stops capture and leaves no relief
/// timer behind. Its own process: the opt-out is process-wide.
@TestOn('vm')
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/ffi/ffi_io.dart' as ffi;
import 'package:livekit_client/src/telemetry/telemetry_io.dart' show telemetryCapturing;

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test('a memory warning after an opt-out elsewhere arms no relief timer', () async {
    final room = Room();
    addTearDown(room.dispose);
    if (room.telemetry == null) {
      markTestSkipped('no native library');
      return;
    }
    // The one-minute relief timers each memory warning creates.
    List<Timer> pressure() {
      final timers = <Timer>[];
      runZoned(
        binding.handleMemoryPressure,
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration == const Duration(minutes: 1)) timers.add(timer);
            return timer;
          },
        ),
      );
      return timers;
    }

    final active = pressure();
    expect(active.where((t) => t.isActive), hasLength(1), reason: 'capturing: relief after a quiet minute');
    // The core's process-wide flag, set without this isolate's Dart state hearing of it: what an
    // opt-out in another isolate looks like from here.
    ffi.telemetryDisable();
    final after = pressure();
    expect(telemetryCapturing, isFalse, reason: 'the memory warning is the next step');
    expect(after, isEmpty);
    expect(active.single.isActive, isFalse, reason: 'stopping capture cancelled the earlier relief');
  });
}
