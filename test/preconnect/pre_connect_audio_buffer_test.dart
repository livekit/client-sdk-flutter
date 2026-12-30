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
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/audio/audio_frame_capture.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/mediastream_mock.dart';
import '../mock/peerconnection_mock.dart';

class _LateAudioTrack extends Fake implements LocalAudioTrack {
  int disposals = 0;

  @override
  Future<bool> dispose() async {
    disposals++;
    return true;
  }
}

class _Capture implements AudioFrameCapture {
  int starts = 0;
  int stops = 0;
  final frames = StreamController<AudioFrame>.broadcast();
  @override
  Stream<AudioFrame> get frameStream => frames.stream;
  @override
  Future<bool> start({
    required rtc.MediaStreamTrack track,
    required String rendererId,
    required int sampleRate,
    required int channels,
    required AudioFormat format,
  }) async {
    starts++;
    return true;
  }

  @override
  Future<void> stop() async {
    stops++;
    await frames.close();
  }
}

class _CountingMediaTrack extends FakeMediaStreamTrack {
  _CountingMediaTrack() : super(id: 'preconnect-mic', kind: 'audio');
  int stops = 0;
  @override
  Future<void> stop() async {
    stops++;
    enabled = false;
  }
}

class _CountingStream extends FakeMediaStream {
  _CountingStream() : super('preconnect-stream');
  int disposals = 0;
  @override
  Future<void> dispose() async {
    disposals++;
  }
}

class _GatedPeerConnection extends MockPeerConnection {
  Completer<void>? transceiverGate;
  final transceiverEntered = Completer<void>();
  int removedSenders = 0;

  @override
  Future<rtc.RTCRtpTransceiver> addTransceiver({
    rtc.MediaStreamTrack? track,
    rtc.RTCRtpMediaType? kind,
    rtc.RTCRtpTransceiverInit? init,
  }) async {
    final gate = transceiverGate;
    if (gate != null) {
      transceiverEntered.complete();
      await gate.future;
    }
    return super.addTransceiver(track: track, kind: kind, init: init);
  }

  @override
  Future<bool> removeTrack(rtc.RTCRtpSender sender) async {
    removedSenders++;
    return super.removeTrack(sender);
  }
}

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

    test('disconnect finishes before pending microphone permission is answered', () async {
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final entered = Completer<void>();
      final permission = Completer<LocalAudioTrack>();
      buffer.createLocalTrack = () {
        entered.complete();
        return permission.future;
      };
      var operationRan = false;
      final start = room.withPreConnectAudio(() async {
        operationRan = true;
      });
      final rejected = expectLater(start, throwsA(anything));
      await entered.future;
      var disconnected = false;
      final disconnect = room.disconnect().then((_) => disconnected = true);
      try {
        await disconnect.timeout(const Duration(milliseconds: 300));
        expect(disconnected, isTrue);
        expect(buffer.isRecording, isFalse);
      } finally {
        permission.completeError(StateError('permission denied'));
        await rejected;
        await disconnect;
      }
      expect(operationRan, isFalse);
    });

    test('late granted permission disposes only the stale track and leaves replacement intact', () async {
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final entered = Completer<void>();
      final permission = Completer<LocalAudioTrack>();
      final lateTrack = _LateAudioTrack();
      buffer.createLocalTrack = () {
        entered.complete();
        return permission.future;
      };
      var oldOperationRan = false;
      final start = room.withPreConnectAudio(() async {
        oldOperationRan = true;
      });
      final rejected = expectLater(start, throwsStateError);
      await entered.future;
      await room.disconnect().timeout(const Duration(seconds: 1));
      buffer.markRecordingForTesting();
      final replacementStarted = Completer<void>();
      final replacementGate = Completer<void>();
      final replacement = room.withPreConnectAudio(() {
        replacementStarted.complete();
        return replacementGate.future;
      });
      await replacementStarted.future;
      final replacementOwner = buffer.recordingOwner;
      try {
        permission.complete(lateTrack);
        await rejected;
        expect(lateTrack.disposals, 1);
        expect(oldOperationRan, isFalse);
        expect(buffer.recordingOwner, same(replacementOwner));
        expect(buffer.isRecording, isTrue);
        expect(buffer.localTrack, isNull);
      } finally {
        replacementGate.complete();
        await replacement;
      }
    });

    test('late denial cannot notify the replacement error handler', () async {
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final entered = Completer<void>();
      final permission = Completer<LocalAudioTrack>();
      buffer.createLocalTrack = () {
        entered.complete();
        return permission.future;
      };
      final oldErrors = <Object>[];
      final replacementErrors = <Object>[];
      final start = room.withPreConnectAudio(() async {}, onError: oldErrors.add);
      final rejected = expectLater(start, throwsStateError);
      await entered.future;
      await room.disconnect().timeout(const Duration(seconds: 1));
      buffer.markRecordingForTesting();
      final replacementStarted = Completer<void>();
      final replacementGate = Completer<void>();
      final replacement = room.withPreConnectAudio(() {
        replacementStarted.complete();
        return replacementGate.future;
      }, onError: replacementErrors.add);
      await replacementStarted.future;
      final owner = buffer.recordingOwner;
      try {
        permission.completeError(StateError('denied'));
        await rejected;
        expect(oldErrors, isEmpty);
        expect(replacementErrors, isEmpty);
        expect(buffer.recordingOwner, same(owner));
        expect(buffer.isRecording, isTrue);
      } finally {
        replacementGate.complete();
        await replacement;
      }
    });

    for (final action in ['reset', 'stop', 'dispose', 'closed engine disconnect']) {
      test('$action finishes before permission and releases late track', () async {
        final room = container.room;
        final buffer = room.preConnectAudioBuffer;
        if (action == 'closed engine disconnect') await room.disconnect();
        final entered = Completer<void>();
        final permission = Completer<LocalAudioTrack>();
        final lateTrack = _LateAudioTrack();
        buffer.createLocalTrack = () {
          entered.complete();
          return permission.future;
        };
        final start = buffer.startRecording(timeout: const Duration(milliseconds: 10));
        final rejected = expectLater(start, throwsStateError);
        await entered.future;
        // The readiness timer can expire while permission remains unanswered.
        await Future<void>.delayed(const Duration(milliseconds: 30));
        try {
          final teardown = switch (action) {
            'reset' => buffer.reset(),
            'stop' => buffer.stopRecording(),
            'dispose' => room.dispose().then<void>((_) {}),
            _ => room.disconnect(),
          };
          await teardown.timeout(const Duration(seconds: 1));
          expect(buffer.isRecording, isFalse);
          expect(buffer.recordingOwner, isNull);
        } finally {
          permission.complete(lateTrack);
          await rejected;
        }
        expect(lateTrack.disposals, 1);
      });
    }

    test('a second wrapped start while acquiring cannot steal the first owner', () async {
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final entered = Completer<void>();
      final permission = Completer<LocalAudioTrack>();
      buffer.createLocalTrack = () {
        entered.complete();
        return permission.future;
      };
      final start = room.withPreConnectAudio(() async {});
      final rejected = expectLater(start, throwsStateError);
      await entered.future;
      final owner = buffer.recordingOwner;
      await expectLater(room.withPreConnectAudio(() async {}), throwsStateError);
      expect(buffer.recordingOwner, same(owner));
      await buffer.reset();
      final lateTrack = _LateAudioTrack();
      permission.complete(lateTrack);
      await rejected;
      expect(lateTrack.disposals, 1);
    });

    test('closed engine disconnect releases the acquired unpublished microphone', () async {
      final room = container.room;
      await room.disconnect();
      final buffer = room.preConnectAudioBuffer;
      final media = _CountingMediaTrack();
      final stream = _CountingStream();
      await stream.addTrack(media);
      final track = LocalAudioTrack(TrackSource.microphone, stream, media, const AudioCaptureOptions());
      final capture = _Capture();
      buffer.createLocalTrack = () async => track;
      buffer.createCapture = () => capture;
      final operationEntered = Completer<void>();
      final credentialGate = Completer<void>();
      final operation = room.withPreConnectAudio(() {
        operationEntered.complete();
        return credentialGate.future;
      });
      await operationEntered.future;
      try {
        expect(track.isActive, isTrue);
        expect(capture.starts, 1);
        expect(room.localParticipant, isNull);
        await room.disconnect().timeout(const Duration(seconds: 1));
        expect(capture.stops, 1);
        expect(track.isDisposed, isTrue);
        expect(track.isActive, isFalse);
        expect(stream.disposals, 1);
        expect(media.enabled, isFalse);
      } finally {
        credentialGate.complete();
        await operation;
        if (!track.isDisposed) await track.dispose();
      }
    });

    Future<(LocalAudioTrack, _CountingStream, _Capture)> configureCapturedTrack() async {
      final buffer = container.room.preConnectAudioBuffer;
      final stream = _CountingStream();
      final media = _CountingMediaTrack();
      await stream.addTrack(media);
      final track = LocalAudioTrack(TrackSource.microphone, stream, media, const AudioCaptureOptions());
      final capture = _Capture();
      buffer.createLocalTrack = () async => track;
      buffer.createCapture = () => capture;
      return (track, stream, capture);
    }

    Future<(LocalAudioTrack, _CountingStream, _Capture)> startCapturedTrack() async {
      final configured = await configureCapturedTrack();
      await container.room.preConnectAudioBuffer.startRecording();
      return configured;
    }

    Future<lk_rtc.AddTrackRequest> sentAddTrack() async {
      for (var i = 0; i < 100; i++) {
        final request = container.wsConnector.sentData
            .map(lk_rtc.SignalRequest.fromBuffer)
            .where((r) => r.hasAddTrack())
            .map((r) => r.addTrack)
            .firstOrNull;
        if (request != null) return request;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      throw StateError('SDK never sent AddTrackRequest');
    }

    void answerPublish(lk_rtc.AddTrackRequest request) {
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          trackPublished: lk_rtc.TrackPublishedResponse(
            cid: request.cid,
            track: lk_models.TrackInfo(sid: 'TR_preconnect', type: lk_models.TrackType.AUDIO),
          ),
        ).writeToBuffer(),
      );
    }

    Future<void> waitUntil(bool Function() predicate) async {
      for (var i = 0; i < 200; i++) {
        if (predicate()) return;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      fail('condition did not become true');
    }

    test('successful Room.connect after readiness timeout preserves pending microphone handoff', () async {
      final room = container.room;
      final (track, stream, capture) = await configureCapturedTrack();
      final joined = Completer<void>();
      final listening = room.events.on<RoomConnectedEvent>((_) {
        if (!joined.isCompleted) joined.complete();
      });
      final operation = room.withPreConnectAudio(() async {
        // Credential acquisition outlives the readiness deadline.
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await container.connectRoom();
      }, timeout: const Duration(milliseconds: 5));
      final request = await sentAddTrack();
      await operation.timeout(const Duration(seconds: 2));
      await waitUntil(() => capture.stops == 1);
      // The primary engine is ready, but the server has not acknowledged
      // microphone publication. Dropping the buffer must not stop the mic.
      expect(room.connectionState, ConnectionState.connected);
      try {
        expect(track.isDisposed, isFalse);
        expect(track.isActive, isTrue);
        expect(stream.disposals, 0);
        expect(room.localParticipant!.audioTrackPublications, isEmpty);
        answerPublish(request);
        await joined.future.timeout(const Duration(seconds: 2));
        expect(
          room.localParticipant!.audioTrackPublications.single.track,
          same(track),
        );
        expect(track.isActive, isTrue);
        expect(stream.disposals, 0);
      } finally {
        await listening();
        await room.disconnect();
      }
      expect(track.isDisposed, isTrue);
      expect(stream.disposals, 1);
    });

    test('Room.dispose during join sender creation emits no uncaught cancellation or connected event', () async {
      await container.dispose();
      final gate = Completer<void>();
      container = E2EContainer(
        peerConnectionCreate:
            (
              configuration, [
              constraints = const <String, dynamic>{},
            ]) async => _GatedPeerConnection()..transceiverGate = gate,
      );
      final room = container.room;
      final (track, stream, capture) = await configureCapturedTrack();
      var connectedEvents = 0;
      room.events.on<RoomConnectedEvent>((_) => connectedEvents++);
      final operation = room.withPreConnectAudio(() => container.connectRoom());
      final request = await sentAddTrack();
      final pc = container.engine.publisher!.pc as _GatedPeerConnection;
      answerPublish(request);
      await pc.transceiverEntered.future.timeout(const Duration(seconds: 2));
      await operation.timeout(const Duration(seconds: 2));
      try {
        await room.dispose().timeout(const Duration(seconds: 2));
        expect(track.isDisposed, isTrue);
        expect(capture.stops, 1);
        expect(stream.disposals, 1);
      } finally {
        gate.complete();
      }
      await waitUntil(() => pc.removedSenders == 1);
      // The real EngineJoinResponseEvent listener must absorb only expected
      // cancellation; the framework treats any uncaught async error as failure.
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(connectedEvents, 0);
      expect(stream.disposals, 1);
    });

    const shortPublishTimeout = ConnectOptions(
      timeouts: Timeouts(
        connection: Duration(seconds: 2),
        debounce: Duration(milliseconds: 20),
        publish: Duration(milliseconds: 150),
        subscribe: Duration(seconds: 2),
        peerConnection: Duration(seconds: 2),
        iceRestart: Duration(seconds: 2),
      ),
    );

    test('disconnect after readiness cleanup releases a still-unpublished microphone', () async {
      final room = container.room;
      final (track, stream, capture) = await configureCapturedTrack();
      var connectedEvents = 0;
      room.events.on<RoomConnectedEvent>((_) => connectedEvents++);
      final operation = room.withPreConnectAudio(
        () => container.connectRoom(connectOptions: shortPublishTimeout),
        timeout: const Duration(milliseconds: 1),
      );
      await sentAddTrack();
      await operation.timeout(const Duration(seconds: 2));
      await waitUntil(() => capture.stops == 1);
      expect(track.isDisposed, isFalse);
      await room.disconnect().timeout(const Duration(seconds: 2));
      expect(track.isDisposed, isTrue);
      expect(stream.disposals, 1);
      // The pending AddTrack fails after its deadline. Expected teardown
      // cancellation should not escape the engine listener.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(connectedEvents, 0);
      expect(stream.disposals, 1);
      expect(room.preConnectAudioBuffer.recordingOwner, isNull);
    });

    test('genuine microphone publication failure is reported and orphan disposed', () async {
      await container.connectRoom(connectOptions: shortPublishTimeout);
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final (track, stream, capture) = await startCapturedTrack();
      final errors = <Object>[];
      buffer.setErrorHandler(errors.add);
      final publish = buffer.publishTo(room.localParticipant!, const AudioPublishOptions(preConnect: true));
      final rejected = expectLater(
        publish,
        throwsA(allOf(isA<TrackPublishException>(), isNot(isA<PreConnectPublicationCancelled>()))),
      );
      await sentAddTrack(); // no server response: genuine publish timeout
      await rejected;
      expect(errors, hasLength(1));
      expect(errors.single, isA<TrackPublishException>());
      expect(track.isDisposed, isTrue);
      expect(stream.disposals, 1);
      expect(capture.stops, 1);
      expect(buffer.recordingOwner, isNull);
    });

    test('publication handoff preserves participant microphone until room disconnect', () async {
      await container.connectRoom();
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final (track, stream, capture) = await startCapturedTrack();
      final publish = buffer.publishTo(room.localParticipant!, const AudioPublishOptions(preConnect: true));
      answerPublish(await sentAddTrack());
      await publish;
      expect(buffer.hasPublishedTrack, isTrue);
      expect(room.localParticipant!.audioTrackPublications.single.track, same(track));
      await buffer.reset();
      expect(capture.stops, 1);
      expect(track.isActive, isTrue);
      expect(track.isDisposed, isFalse);
      expect(stream.disposals, 0);
      await room.disconnect();
      expect(track.isDisposed, isTrue);
      expect(stream.disposals, 1);
    });

    test('reset while publication awaits server cannot register a disposed microphone', () async {
      await container.connectRoom();
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final (track, stream, capture) = await startCapturedTrack();
      final publish = buffer.publishTo(room.localParticipant!, const AudioPublishOptions(preConnect: true));
      final rejected = expectLater(publish, throwsA(isA<TrackPublishException>()));
      final request = await sentAddTrack();
      await buffer.reset().timeout(const Duration(seconds: 1));
      expect(track.isDisposed, isTrue);
      expect(stream.disposals, 1);
      expect(capture.stops, 1);
      answerPublish(request);
      await rejected;
      expect(room.localParticipant!.audioTrackPublications, isEmpty);
      await room.disconnect();
      expect(stream.disposals, 1);
    });

    test('cancel while RTP sender creation is pending releases only that sender', () async {
      await container.dispose();
      container = E2EContainer(
        peerConnectionCreate: (configuration, [constraints = const <String, dynamic>{}]) async =>
            _GatedPeerConnection(),
      );
      await container.connectRoom();
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final (track, stream, capture) = await startCapturedTrack();
      final pc = container.engine.publisher!.pc as _GatedPeerConnection;
      final gate = Completer<void>();
      pc.transceiverGate = gate;
      final publish = buffer.publishTo(room.localParticipant!, const AudioPublishOptions(preConnect: true));
      final rejected = expectLater(publish, throwsA(isA<TrackPublishException>()));
      answerPublish(await sentAddTrack());
      await pc.transceiverEntered.future;
      try {
        await buffer.reset().timeout(const Duration(seconds: 1));
        expect(track.isDisposed, isTrue);
        expect(capture.stops, 1);
        expect(stream.disposals, 1);
      } finally {
        gate.complete();
        await rejected;
      }
      expect(pc.removedSenders, 1);
      expect(room.localParticipant!.audioTrackPublications, isEmpty);
      await room.disconnect();
      expect(stream.disposals, 1);
    });

    test('stale negotiation cannot replace or clear a surviving track sender', () async {
      await container.dispose();
      container = E2EContainer(
        peerConnectionCreate: (configuration, [constraints = const <String, dynamic>{}]) async =>
            _GatedPeerConnection(),
      );
      await container.connectRoom();
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final (track, stream, _) = await startCapturedTrack();
      final pc = container.engine.publisher!.pc as _GatedPeerConnection;
      // Stand-in for a replacement publication's already installed sender.
      final replacementPc = MockPeerConnection();
      final replacement = await replacementPc.addTransceiver(track: track.mediaStreamTrack);
      final gate = Completer<void>();
      pc.transceiverGate = gate;
      final publish = buffer.publishTo(room.localParticipant!, const AudioPublishOptions(preConnect: true));
      final rejected = expectLater(publish, throwsA(isA<TrackPublishException>()));
      answerPublish(await sentAddTrack());
      await pc.transceiverEntered.future;
      try {
        buffer.invalidateForTeardown();
        track.transceiver = replacement;
      } finally {
        gate.complete();
        await rejected;
      }
      expect(pc.removedSenders, 1);
      expect(track.transceiver, same(replacement));
      expect(track.isDisposed, isFalse);
      expect(stream.disposals, 0);
      await buffer.reset();
      expect(stream.disposals, 1);
      await replacementPc.close();
    });

    test('old publication cannot register against a replacement publisher transport', () async {
      await container.connectRoom();
      final room = container.room;
      final buffer = room.preConnectAudioBuffer;
      final (track, stream, _) = await startCapturedTrack();
      final participant = room.localParticipant!;
      final publication = buffer.publishTo(participant, const AudioPublishOptions(preConnect: true));
      final rejected = expectLater(publication, throwsA(isA<PreConnectPublicationCancelled>()));
      final request = await sentAddTrack();
      final oldPublisher = container.engine.publisher;
      // A full reconnect can replace its transport while reusing the same
      // LocalParticipant and preserved microphone. Hold the exact old reply.
      container.engine.publisher = null;
      try {
        answerPublish(request);
        await rejected;
        expect(participant.audioTrackPublications, isEmpty);
        expect(track.isDisposed, isFalse);
        expect(stream.disposals, 0);
      } finally {
        container.engine.publisher = oldPublisher;
        await buffer.reset();
      }
      expect(track.isDisposed, isTrue);
      expect(stream.disposals, 1);
    });

    test('explicit stop releases unpublished track and repeated reset is idempotent', () async {
      final buffer = container.room.preConnectAudioBuffer;
      final (track, stream, capture) = await startCapturedTrack();
      await buffer.stopRecording();
      expect(track.isDisposed, isTrue);
      expect(stream.disposals, 1);
      await buffer.reset();
      await buffer.reset();
      expect(capture.stops, 1);
      expect(stream.disposals, 1);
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
