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
  int listens = 0;
  int cancels = 0;

  @override
  void onListen(Object? arguments, MockStreamHandlerEventSink events) => listens++;

  @override
  void onCancel(Object? arguments) => cancels++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methodChannel = MethodChannel('livekit_client');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  late _MockAudioTrack track;
  late _RecordingStreamHandler streamHandler;

  setUp(() {
    calls.clear();
    final mediaTrack = _MockMediaStreamTrack();
    when(mediaTrack.id).thenReturn('android-track');
    track = _MockAudioTrack(mediaTrack);
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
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
    streamHandler = _RecordingStreamHandler();
    messenger.setMockStreamHandler(
      EventChannel('io.livekit.audio.visualizer/eventChannel-android-track-${visualizer.visualizerId}'),
      streamHandler,
    );
    return visualizer;
  }

  test('Android startup failure never subscribes or sends a stop', () async {
    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      calls.add(call);
      return call.method == 'startVisualizer' ? false : null;
    });
    final visualizer = createVisualizer();

    await visualizer.start();
    await visualizer.stop();

    expect(streamHandler.listens, 0);
    expect(calls.map((call) => call.method), ['startVisualizer']);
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
