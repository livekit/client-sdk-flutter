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
import 'package:logging/logging.dart';

import 'package:livekit_client/src/audio/audio_frame_capture.dart';
import 'package:livekit_client/src/audio/audio_frame_capture_native.dart';
import 'package:livekit_client/src/logger.dart';
import 'package:livekit_client/src/support/native.dart';
import '../mock/media_stream_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  test('a malformed frame stream warns once per episode', () async {
    messenger.setMockMethodCallHandler(Native.channel, (call) async => true);
    addTearDown(() => messenger.setMockMethodCallHandler(Native.channel, null));
    final events = [
      for (var i = 0; i < 5; i++) {'sampleRate': 'not a rate $i'},
      {
        'sampleRate': 48000,
        'channels': 1,
        'data': Uint8List(4),
        'commonFormat': 'int16',
      },
    ];
    const channel = EventChannel('io.livekit.audio.renderer/channel-r1');
    messenger.setMockStreamHandler(
      channel,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          for (final event in events) {
            sink.success(event);
          }
        },
      ),
    );
    addTearDown(() => messenger.setMockStreamHandler(channel, null));
    hierarchicalLoggingEnabled = true;
    final level = logger.level;
    logger.level = Level.ALL;
    addTearDown(() => logger.level = level);
    final records = <LogRecord>[];
    final listening = logger.onRecord.listen(records.add);
    addTearDown(listening.cancel);

    final capture = AudioFrameCaptureNative();
    final frames = <AudioFrame>[];
    capture.frameStream.listen(frames.add);
    final started = await capture.start(
      track: FakeMediaStreamTrack(id: 'track', kind: 'audio'),
      rendererId: 'r1',
      sampleRate: 48000,
      channels: 1,
      format: AudioFormat.Int16,
    );
    expect(started, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final parsing = records.where(
      (r) => r.message.startsWith(
        '[AudioFrameCapture] Error parsing native event',
      ),
    );
    expect(parsing.where((r) => r.level == Level.WARNING), hasLength(1));
    expect(parsing.where((r) => r.level == Level.FINE), hasLength(4));
    expect(frames, hasLength(1), reason: 'a good frame still arrives');
    await capture.stop();
  });

  group('episodes', () {
    const recovery = AudioFrameCaptureNative.recoveryFrames;
    final good = {
      'sampleRate': 48000,
      'channels': 1,
      'data': Uint8List(4),
      'commonFormat': 'int16',
    };
    Map<String, Object> badRate(int i) => {'sampleRate': 'not a rate $i'};
    final noData = {'sampleRate': 48000, 'channels': 1};
    late List<LogRecord> records;
    var renderer = 0;

    setUp(() {
      messenger.setMockMethodCallHandler(Native.channel, (call) async => true);
      addTearDown(
        () => messenger.setMockMethodCallHandler(Native.channel, null),
      );
      hierarchicalLoggingEnabled = true;
      final level = logger.level;
      logger.level = Level.ALL;
      addTearDown(() => logger.level = level);
      records = [];
      final listening = logger.onRecord.listen(records.add);
      addTearDown(listening.cancel);
    });

    /// Feeds [events] to a new capture and returns the levels of its parse failure logs.
    Future<List<String>> levels(List<Map<String, Object>> events) async {
      final id = 'episodes-${renderer++}';
      final channel = EventChannel('io.livekit.audio.renderer/channel-$id');
      messenger.setMockStreamHandler(
        channel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            for (final event in events) {
              sink.success(event);
            }
          },
        ),
      );
      addTearDown(() => messenger.setMockStreamHandler(channel, null));
      final capture = AudioFrameCaptureNative();
      var frames = 0;
      capture.frameStream.listen((_) => frames++);
      records.clear();
      await capture.start(
        track: FakeMediaStreamTrack(id: id, kind: 'audio'),
        rendererId: id,
        sampleRate: 48000,
        channels: 1,
        format: AudioFormat.Int16,
      );
      final expected = events.where((e) => identical(e, good)).length;
      for (var i = 0; i < 4000 && frames < expected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(frames, expected, reason: 'every good frame is delivered');
      await capture.stop();
      return [
        for (final r in records)
          if (r.message.startsWith(
            '[AudioFrameCapture] Error parsing native event',
          ))
            r.level.name,
      ];
    }

    List<Map<String, Object>> goods(int n) => List.filled(n, good);

    test(
      'healthy frames before the first failure do not delay its warning',
      () async {
        expect(await levels([...goods(50), badRate(0)]), ['WARNING']);
        // A long healthy start does not raise the bar for the next episode.
        expect(await levels([...goods(5000), badRate(0), ...goods(recovery), noData]), ['WARNING', 'WARNING']);
        expect(
          await levels([
            ...goods(50),
            badRate(0),
            ...goods(50),
            badRate(1),
            ...goods(50),
            noData,
          ]),
          ['WARNING', 'FINE', 'FINE'],
        );
      },
    );

    test('failures separated by long healthy runs all warn', () async {
      final events = [
        for (var i = 0; i < 10; i++) ...[...goods(5000), badRate(i)],
      ];
      expect(await levels(events), List.filled(10, 'WARNING'));
    });

    test('every episode needs the same recovery, however many came before', () async {
      final events = [
        badRate(0),
        for (var i = 1; i <= 10; i++) ...[...goods(recovery), badRate(i)],
      ];
      expect(await levels(events), List.filled(11, 'WARNING'));
    });

    test('an episode ends after exactly the recovery frames', () async {
      final events = [
        badRate(0),
        ...goods(recovery - 1),
        badRate(1),
        ...goods(recovery),
        noData,
      ];
      final logged = await levels(events);
      expect(logged, ['WARNING', 'FINE', 'WARNING']);
      expect(
        records.where((r) => r.level == Level.WARNING).last.message,
        contains("type 'Null'"),
      );
    });

    test('sustained and alternating failures warn once', () async {
      expect(await levels([for (var i = 0; i < 2000; i++) badRate(i)]), [
        'WARNING',
        ...List.filled(1999, 'FINE'),
      ]);
      expect(
        await levels([
          for (var i = 0; i < 1000; i++) ...[badRate(i), good],
        ]),
        ['WARNING', ...List.filled(999, 'FINE')],
      );
      expect(
        await levels([
          for (var i = 0; i < 20; i++) ...[badRate(i), ...goods(recovery - 1)],
        ]),
        ['WARNING', ...List.filled(19, 'FINE')],
      );
    });
  });
}
