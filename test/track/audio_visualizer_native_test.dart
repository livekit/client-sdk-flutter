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

import 'dart:async';

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:mockito/mockito.dart';

import 'package:livekit_client/src/events.dart' show AudioVisualizerEvent;
import 'package:livekit_client/src/track/audio_visualizer.dart';
import 'package:livekit_client/src/track/audio_visualizer_native.dart';
import 'package:livekit_client/src/track/local/local.dart' show AudioTrack;

class _MockMediaStreamTrack extends Mock implements rtc.MediaStreamTrack {}

class _MockAudioTrack extends Mock implements AudioTrack {
  @override
  rtc.MediaStreamTrack get mediaStreamTrack => mediaTrack;

  final rtc.MediaStreamTrack mediaTrack;

  _MockAudioTrack(this.mediaTrack);
}

class _RecordingStreamHandler extends MockStreamHandler {
  final List<String> sequence;
  int listens = 0;
  int cancels = 0;
  MockStreamHandlerEventSink? eventSink;

  _RecordingStreamHandler(this.sequence);

  @override
  void onListen(Object? arguments, MockStreamHandlerEventSink events) {
    listens++;
    eventSink = events;
    sequence.add('listen');
  }

  @override
  void onCancel(Object? arguments) {
    cancels++;
    sequence.add('cancel');
    eventSink = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methodChannel = MethodChannel('livekit_client');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final sequence = <String>[];
  late _MockAudioTrack track;
  late _RecordingStreamHandler streamHandler;
  var currentTrackId = 'android-track';

  setUp(() {
    calls.clear();
    sequence.clear();
    currentTrackId = 'android-track';
    final mediaTrack = _MockMediaStreamTrack();
    when(mediaTrack.id).thenAnswer((_) => currentTrackId);
    track = _MockAudioTrack(mediaTrack);
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
      sequence.add(call.method);
      return call.method == 'startVisualizer' ? true : null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(methodChannel, null);
  });

  AudioVisualizerNative createVisualizer({bool isAndroid = true}) {
    final visualizer = AudioVisualizerNative.forTesting(
      track,
      visualizerOptions: const AudioVisualizerOptions(),
      isAndroid: isAndroid,
    );
    streamHandler = _RecordingStreamHandler(sequence);
    messenger.setMockStreamHandler(
      EventChannel('io.livekit.audio.visualizer/eventChannel-android-track-${visualizer.visualizerId}'),
      streamHandler,
    );
    return visualizer;
  }

  test('Android startup failure cleans up without subscribing', () async {
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
      return call.method == 'startVisualizer' ? false : null;
    });
    final visualizer = createVisualizer();

    await visualizer.start();
    await visualizer.stop();

    expect(streamHandler.listens, 0);
    expect(calls.map((call) => call.method), ['startVisualizer', 'stopVisualizer']);
    await visualizer.dispose();
  });

  test('non-Android startup failure retains legacy event subscription behavior', () async {
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
      return call.method == 'startVisualizer' ? false : null;
    });
    final visualizer = createVisualizer(isAndroid: false);

    await visualizer.start();
    await Future<void>.delayed(Duration.zero);
    await visualizer.stop();

    expect(streamHandler.listens, 1);
    expect(streamHandler.cancels, 1);
    expect(calls.map((call) => call.method), ['startVisualizer', 'stopVisualizer']);
    await visualizer.dispose();
  });

  test('Android successful startup subscribes and stop cancels before native stop', () async {
    final visualizer = createVisualizer();

    await visualizer.start();
    await Future<void>.delayed(Duration.zero);
    await visualizer.stop();

    expect(streamHandler.listens, 1);
    expect(streamHandler.cancels, 1);
    expect(calls.map((call) => call.method), ['startVisualizer', 'stopVisualizer']);
    expect(sequence.indexOf('cancel'), lessThan(sequence.indexOf('stopVisualizer')));
    await visualizer.dispose();
  });

  test('dispose cancels a queued event before native stop and emits nothing', () async {
    final visualizer = createVisualizer();
    final emittedEvents = <AudioVisualizerEvent>[];
    final subscription = visualizer.events.streamCtrl.stream.listen(emittedEvents.add);

    await visualizer.start();
    await Future<void>.delayed(Duration.zero);
    streamHandler.eventSink!.success([1, 2, 3]);
    await visualizer.dispose();
    await Future<void>.delayed(Duration.zero);

    expect(emittedEvents, isEmpty);
    expect(streamHandler.cancels, 1);
    expect(sequence.indexOf('cancel'), lessThan(sequence.indexOf('stopVisualizer')));
    await subscription.cancel();
  });

  test('dispose during startup stops native visualizer without subscribing', () async {
    final visualizer = createVisualizer();
    final started = Completer<bool>();
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
      sequence.add(call.method);
      if (call.method == 'startVisualizer') return started.future;
      return null;
    });

    final startFuture = visualizer.start();
    await Future<void>.delayed(Duration.zero);
    final disposeFuture = visualizer.dispose();
    started.complete(true);
    await Future.wait([startFuture, disposeFuture]);

    expect(calls.map((call) => call.method), ['startVisualizer', 'stopVisualizer']);
    expect(streamHandler.listens, 0);
    expect(calls.last.arguments['trackId'], 'android-track');
  });

  test('changed track still stops using the startup track ID', () async {
    final visualizer = createVisualizer();

    await visualizer.start();
    await Future<void>.delayed(Duration.zero);
    currentTrackId = 'replacement-track';
    await visualizer.stop();

    expect(calls.last.method, 'stopVisualizer');
    expect(calls.last.arguments['trackId'], 'android-track');
    await visualizer.dispose();
  });

  test('successful stop allows a later start and repeated calls are idempotent', () async {
    final visualizer = createVisualizer();

    await visualizer.start();
    await visualizer.start();
    await Future<void>.delayed(Duration.zero);
    await visualizer.stop();
    currentTrackId = 'android-track';
    await visualizer.start();
    await Future<void>.delayed(Duration.zero);
    await visualizer.stop();
    await visualizer.stop();

    expect(calls.map((call) => call.method), [
      'startVisualizer',
      'stopVisualizer',
      'startVisualizer',
      'stopVisualizer',
    ]);
    expect(streamHandler.listens, 2);
    expect(streamHandler.cancels, 2);
    await visualizer.dispose();
  });

  test('a failed stop retains ownership and retry stops the original track', () async {
    // This models Dart method-channel calls only, not native visualizer registry state.
    final visualizer = createVisualizer();
    var stopFailed = false;
    var nativeVisualizerRunning = false;
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'startVisualizer':
          if (nativeVisualizerRunning) return false;
          nativeVisualizerRunning = true;
          return true;
        case 'stopVisualizer':
          if (!stopFailed) {
            stopFailed = true;
            throw PlatformException(code: 'VISUALIZER_ERROR');
          }
          nativeVisualizerRunning = false;
          return null;
      }
      return null;
    });

    await visualizer.start();
    await Future<void>.delayed(Duration.zero);
    await visualizer.stop();
    currentTrackId = 'replacement-track';
    await visualizer.start();
    await visualizer.stop();
    currentTrackId = 'android-track';
    await visualizer.start();
    await Future<void>.delayed(Duration.zero);
    await visualizer.stop();

    expect(calls.map((call) => call.method), [
      'startVisualizer',
      'stopVisualizer',
      'stopVisualizer',
      'startVisualizer',
      'stopVisualizer',
    ]);
    expect(calls.where((call) => call.method == 'stopVisualizer').map((call) => call.arguments['trackId']), [
      'android-track',
      'android-track',
      'android-track',
    ]);
    expect(streamHandler.listens, 2);
    expect(streamHandler.cancels, 2);
    expect(nativeVisualizerRunning, isFalse);
    await visualizer.dispose();
  });

  test('failed Android startup retries cleanup before allowing another start', () async {
    final visualizer = createVisualizer();
    var startFailed = false;
    var cleanupFailed = false;
    var nativeVisualizerRunning = false;
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'startVisualizer':
          if (!startFailed) {
            startFailed = true;
            nativeVisualizerRunning = true;
            throw PlatformException(code: 'VISUALIZER_ERROR');
          }
          nativeVisualizerRunning = true;
          return true;
        case 'stopVisualizer':
          if (!cleanupFailed) {
            cleanupFailed = true;
            throw PlatformException(code: 'VISUALIZER_ERROR');
          }
          nativeVisualizerRunning = false;
          return null;
      }
      return null;
    });

    await visualizer.start();
    await visualizer.start();
    await visualizer.stop();
    expect(streamHandler.listens, 0);
    expect(nativeVisualizerRunning, isFalse);

    await visualizer.start();
    await Future<void>.delayed(Duration.zero);
    await visualizer.stop();

    expect(calls.map((call) => call.method), [
      'startVisualizer',
      'stopVisualizer',
      'stopVisualizer',
      'startVisualizer',
      'stopVisualizer',
    ]);
    expect(streamHandler.listens, 1);
    expect(streamHandler.cancels, 1);
    expect(nativeVisualizerRunning, isFalse);
    await visualizer.dispose();
  });

  test('stop waits for Android startup before stopping the captured track', () async {
    final visualizer = createVisualizer();
    final started = Completer<bool>();
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
      if (call.method == 'startVisualizer') return started.future;
      return null;
    });

    final startFuture = visualizer.start();
    final stopFuture = visualizer.stop();
    await Future<void>.delayed(Duration.zero);
    expect(calls.map((call) => call.method), ['startVisualizer']);
    started.complete(true);
    await Future.wait([startFuture, stopFuture]);

    expect(calls.map((call) => call.method), ['startVisualizer', 'stopVisualizer']);
    expect(calls.last.arguments['trackId'], 'android-track');
    await visualizer.dispose();
  });
}
