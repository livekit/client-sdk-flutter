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

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import '../mock/e2e_container.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the device listener observes Hardware without initializing it at Room startup or peer creation', () async {
    const channel = MethodChannel('FlutterWebRTC.Method');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'getSources' ? {'sources': []} : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final container = E2EContainer();
    addTearDown(container.dispose);
    final telemetry = container.room.telemetry;
    if (telemetry == null) {
      markTestSkipped('no native library');
      return;
    }
    await Future<void>.delayed(Duration.zero);
    expect(rtc.WebRTC.initialized, isFalse);
    await LiveKitClient.initialize();
    expect(calls.map((c) => c.method), ['initialize']);
    expect(calls.single.arguments['options']['enableWARP'], true);
    await container.connectRoom();
    await Future<void>.delayed(Duration.zero);
    expect(calls.map((c) => c.method), ['initialize']);
    // First explicit Hardware access enumerates devices. The same controller already has
    // telemetry's listener even under flutter test, and opting out unregisters it.
    final devices = Hardware.instance.onDeviceChange;
    expect(devices.hasListener, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(calls.map((c) => c.method), ['initialize', 'getSources']);
    await LiveKitClient.disableTelemetry();
    expect(devices.hasListener, isFalse);
  });

  for (final unprintable in [false, true]) {
    test('a camera that fails with ${unprintable ? 'an unprintable' : 'a plain'} error rethrows that error', () async {
      final options = _FailingOptions(unprintable ? _Unprintable() : StateError('camera'));
      Object? caught;
      try {
        await LocalVideoTrack.createCameraTrack(options);
      } catch (error) {
        caught = error;
      }
      expect(identical(caught, options.error), isTrue, reason: 'telemetry never replaces the app\'s error');
    });
  }
}

/// Camera options whose constraints cannot be built.
class _FailingOptions extends CameraCaptureOptions {
  _FailingOptions(this.error);
  final Object error;

  @override
  Map<String, dynamic> toMediaConstraintsMap() => throw error;
}

/// An error whose text cannot be formatted.
class _Unprintable {
  @override
  String toString() => throw StateError('unprintable');
}
