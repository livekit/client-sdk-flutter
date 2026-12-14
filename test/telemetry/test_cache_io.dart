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
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/src/telemetry/telemetry_io.dart' show storageDirectory;

/// Every test file runs in its own process of the same executable, so they would share one
/// telemetry cache folder: one file's opt-out would purge another's pending batches, and the
/// collector story would upload other files' records. Each process gets a folder that it creates
/// (unique, owner-only) and deletes at its end. An isolate does not inherit [storageDirectory]: a
/// test that installs the pipeline in another isolate passes it explicitly.
Future<void> withTestTelemetryCache(FutureOr<void> Function() testMain) async {
  final owned = Directory.systemTemp.createTempSync('livekit-telemetry-test-');
  storageDirectory = '${owned.path}/cache';
  tearDownAll(() async {
    // The core can still be writing a batch into it: retry, then fail the run with the error.
    for (var attempt = 1; ; attempt++) {
      try {
        if (owned.existsSync()) await owned.delete(recursive: true);
        return;
      } on FileSystemException catch (_) {
        if (attempt == 3) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
  });
  await testMain();
}
