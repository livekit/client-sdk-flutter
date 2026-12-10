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

/// An opt-out that the install sees in its first step stops capture, and the install registers
/// nothing after that. Its own process: the opt-out is process-wide.
@TestOn('vm')
library;

import 'package:flutter/widgets.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/ffi/ffi_io.dart' as ffi;
import 'package:livekit_client/src/support/sdk_logger.dart';
import 'package:livekit_client/src/telemetry/telemetry_io.dart' show telemetryCapturing;

/// Opts the process out from inside the device instrument's initial state read, the way another
/// isolate can at that moment, and records the observers it holds.
class _Binding extends AutomatedTestWidgetsFlutterBinding {
  bool optOutOnRead = false;
  final observers = <WidgetsBindingObserver>{};

  @override
  AppLifecycleState? get lifecycleState {
    if (optOutOnRead) {
      optOutOnRead = false;
      ffi.telemetryDisable();
    }
    return super.lifecycleState;
  }

  @override
  void addObserver(WidgetsBindingObserver observer) {
    observers.add(observer);
    super.addObserver(observer);
  }

  @override
  bool removeObserver(WidgetsBindingObserver observer) {
    observers.remove(observer);
    return super.removeObserver(observer);
  }
}

void main() {
  final binding = _Binding();

  test('an opt-out during the install leaves nothing registered', () async {
    binding.optOutOnRead = true;
    final room = Room();
    expect(binding.optOutOnRead, isFalse, reason: 'the install read the initial state');
    final bool disabled;
    try {
      disabled = ffi.telemetryIsDisabled();
    } catch (_) {
      markTestSkipped('no native library');
      return;
    }
    expect(disabled, isTrue);
    expect(telemetryCapturing, isFalse);
    expect(binding.observers, isEmpty, reason: 'the device instrument unregistered its observer');
    expect(sdkFilteredWarningCapture, isNull, reason: 'the log hook was never installed');
    expect(sdkWarningListen, isNull);
    await room.dispose();
  });
}
