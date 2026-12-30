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

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import '../mock/e2e_container.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PreConnectAudioBuffer.startRecording', () {
    late E2EContainer container;

    setUp(() {
      container = E2EContainer();
    });

    tearDown(() async {
      await container.dispose();
    });

    // In the test environment LocalAudioTrack.create() always fails (no
    // platform channels), which stands in for a real create failure such as
    // a denied microphone permission.
    test('stays reusable after track creation fails', () async {
      final buffer = container.room.preConnectAudioBuffer;
      final errors = <Object>[];
      buffer.setErrorHandler(errors.add);

      await expectLater(
        buffer.startRecording(timeout: const Duration(milliseconds: 50)),
        throwsA(anything),
      );

      // The buffer must return to an idle state, not stay latched on
      // _isRecording so that retries are silently ignored.
      expect(buffer.isRecording, isFalse);
      expect(errors, hasLength(1));

      // A retry reaches track creation again and reports its own failure
      // instead of returning early as "already recording".
      await expectLater(
        buffer.startRecording(timeout: const Duration(milliseconds: 50)),
        throwsA(anything),
      );
      expect(buffer.isRecording, isFalse);
      expect(errors, hasLength(2));

      // The agent-ready timeout was cancelled by the cleanup. If it were
      // still armed, it would complete the unobserved agentReadyFuture with
      // a TimeoutException and fail this test as an unhandled error.
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });

    test('late successful wrapper waits on its own readiness, not the replacement recording', () async {
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final oldStarted = Completer<void>();
      final oldGate = Completer<int>();
      buffer.markRecordingForTesting();
      final old = room.withPreConnectAudio(() {
        oldStarted.complete();
        return oldGate.future;
      });
      await oldStarted.future;
      final originalOwner = buffer.recordingOwner;
      await room.disconnect();
      expect(buffer.recordingOwner, isNull);

      buffer.markRecordingForTesting();
      final replacementStarted = Completer<void>();
      final replacementGate = Completer<int>();
      final replacement = room.withPreConnectAudio(() {
        replacementStarted.complete();
        return replacementGate.future;
      });
      await replacementStarted.future;
      final replacementOwner = buffer.recordingOwner;
      expect(replacementOwner, isNot(same(originalOwner)));
      try {
        oldGate.complete(1);
        expect(await old, 1);
        await Future<void>.delayed(Duration.zero);
        expect(buffer.isRecording, isTrue);
        expect(buffer.recordingOwner, same(replacementOwner));

        // The replacement is legitimately stopped and its readiness resolves,
        // while its operation is still running. The old wait must not reset it.
        await buffer.stopRecording();
        await Future<void>.delayed(Duration.zero);
        expect(buffer.recordingOwner, same(replacementOwner));

        replacementGate.complete(2);
        expect(await replacement, 2);
        await Future<void>.delayed(Duration.zero);
        expect(buffer.recordingOwner, isNull);
        expect(buffer.isRecording, isFalse);
      } finally {
        if (!replacementGate.isCompleted) replacementGate.complete(2);
        await replacement;
      }
    });

    test('current wrapped operation failure still stops recording and resets ownership', () async {
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      buffer.markRecordingForTesting();
      await expectLater(
        room.withPreConnectAudio<void>(() async {
          throw StateError('operation failed');
        }),
        throwsStateError,
      );
      expect(buffer.isRecording, isFalse);
      expect(buffer.recordingOwner, isNull);
    });

    test('cleans up even when the error handler throws', () async {
      final buffer = container.room.preConnectAudioBuffer;
      var callbackCalls = 0;
      buffer.setErrorHandler((error) {
        callbackCalls++;
        throw StateError('app callback bug');
      });

      // The original track creation failure must reach the caller, not the
      // callback's own error, and cleanup must still run.
      await expectLater(
        buffer.startRecording(timeout: const Duration(milliseconds: 50)),
        throwsA(isNot(isA<StateError>())),
      );

      expect(callbackCalls, 1);
      expect(buffer.isRecording, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
  });
}
