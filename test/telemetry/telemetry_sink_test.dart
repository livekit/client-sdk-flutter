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

/// What reaches the collector from the public API: which call a late handler's records belong to,
/// which text SDK warnings export, and capture across an app's logger reconfiguration. Runs like
/// the collector story (telemetry_e2e_test.dart): skipped locally without `LK_TELEMETRY_ENDPOINT`,
/// failing on CI.
@TestOn('vm')
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:logging/logging.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/ffi/ffi_io.dart' as ffi;
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/native.dart';
import 'package:livekit_client/src/telemetry/telemetry.dart';
import '../mock/e2e_container.dart';
import '../mock/media_stream_mock.dart';
import '../mock/peerconnection_mock.dart';
import 'telemetry_e2e_test.dart' show OtlpFile, OtlpLog, OtlpSpan, collectorOutput;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null; // the core posts to the real collector

  final endpoint = Platform.environment['LK_TELEMETRY_ENDPOINT'];
  final skip = endpoint == null && !Platform.environment.containsKey('CI') ? 'LK_TELEMETRY_ENDPOINT is not set' : null;
  late String marker;
  late int since;

  setUp(() {
    expect(endpoint, isNotNull, reason: 'CI runs this against its collector: set LK_TELEMETRY_ENDPOINT');
    marker = 'sink-${DateTime.now().microsecondsSinceEpoch}';
    since = DateTime.now().microsecondsSinceEpoch * 1000;
  });

  /// The collector's logs from this test, once records with each body in [last] arrived. Records
  /// reach the core in order per Room or process: each goes where the records before it went.
  Future<List<OtlpLog>> exported(List<String> last) async {
    for (var i = 0; i < 100; i++) {
      await ffi.telemetryFlush();
      final logs = OtlpFile(collectorOutput, since: since).logs;
      if (last.every((body) => logs.any((l) => l.body == body))) return logs;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    fail('$last never reached the collector');
  }

  test('a handler that outlives its call files nothing under the next call', skip: skip, () async {
    final container = E2EContainer();
    addTearDown(container.dispose);
    final room = container.room;
    var quick = 0;
    room.registerRpcMethod('quick', (_) async {
      logger.warning('quick-$marker-${++quick}');
      return 'ok';
    });
    final entered = Completer<void>(), release = Completer<void>();
    room.registerRpcMethod('late', (_) async {
      entered.complete();
      await release.future;
      logger.warning('late-$marker');
      throw StateError('late-error-$marker');
    });
    void request(String method) => container.deliverInboundDataPacket(
      lk_models.DataPacket(
        participantIdentity: 'caller',
        rpcRequest: lk_models.RpcRequest(method: method, id: '$method-$marker', payload: '', version: 1),
      ),
    );

    await container.connectRoom();
    room.emitTelemetryEvent('sink.call', attributes: {'e2e.marker': marker, 'call': 'a'});
    request('quick'); // control: a handler that ends inside its call
    request('late');
    await entered.future.timeout(const Duration(seconds: 5));
    await room.disconnect();
    final connecting = room.connect('wss://second.invalid', 'synthetic'); // another host
    await container.answerJoin();
    await connecting;
    room.emitTelemetryEvent('sink.call', attributes: {'e2e.marker': marker, 'call': 'b'});
    request('quick'); // control: B's own handler
    final uncaught = logger.onRecord.firstWhere((r) => r.message.contains('late-error-$marker'));
    release.complete();
    await uncaught.timeout(const Duration(seconds: 5)); // the late handler finished on B
    await Future<void>.delayed(Duration.zero); // out of the logger's delivery, which completed it
    room.emitTelemetryEvent('sink.end.$marker'); // after everything B could have received
    final logs = await exported(['custom.sink.end.$marker']);

    String traceOf(String call) =>
        logs.singleWhere((l) => l.eventName == 'custom.sink.call' && l.attributes['call'] == call).traceId;
    final (a, b) = (traceOf('a'), traceOf('b'));
    expect(a, isNot(b), reason: 'each connect is its own call');
    expect(logs.singleWhere((l) => l.body == 'quick-$marker-1').traceId, a);
    expect(logs.singleWhere((l) => l.body == 'quick-$marker-2').traceId, b);
    expect(logs.where((l) => l.body == 'late-$marker'), isEmpty, reason: 'A ended: its handler\'s log is dropped');
    expect(logs.where((l) => l.body == 'Uncaught error returned by RPC handler' && l.traceId == b), isEmpty);
  });

  // The second track shows what A's republish loop does after B joined: its publish runs in A's
  // zone, so B gets no span and capture drops the app's log, with or without one.
  for (final appLog in [false, true]) {
    test(
      'a republish that outlives its call files nothing under the next call (app log: $appLog)',
      skip: skip,
      () async {
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const webrtc = MethodChannel('FlutterWebRTC.Method');
        var microphones = 0;
        messenger.setMockMethodCallHandler(webrtc, (call) async {
          if (call.method == 'getRtpReceiverCapabilities') {
            return {'codecs': [], 'headerExtensions': [], 'fecMechanisms': []};
          }
          if (call.method != 'getUserMedia') return null;
          final id = 'mic-${++microphones}';
          return {
            'streamId': 'local_stream',
            'audioTracks': [
              {'id': id, 'label': id, 'kind': 'audio', 'enabled': true},
            ],
            'videoTracks': [],
          };
        });
        addTearDown(() => messenger.setMockMethodCallHandler(webrtc, null));
        resetMockDataChannels();
        final container = E2EContainer();
        addTearDown(container.dispose);
        final room = container.room;
        final ws = container.wsConnector;
        int addTracks() => ws.sentData.map(lk_rtc.SignalRequest.fromBuffer).where((r) => r.hasAddTrack()).length;
        Future<void> acknowledgeNext(int before, String sid) async {
          for (var i = 0; i < 200 && addTracks() <= before; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          final request = ws.sentData.map(lk_rtc.SignalRequest.fromBuffer).lastWhere((r) => r.hasAddTrack());
          ws.onData(
            lk_rtc.SignalResponse(
              trackPublished: lk_rtc.TrackPublishedResponse(
                cid: request.addTrack.cid,
                track: lk_models.TrackInfo(
                  sid: sid,
                  type: lk_models.TrackType.AUDIO,
                  source: lk_models.TrackSource.MICROPHONE,
                ),
              ),
            ).writeToBuffer(),
          );
        }

        await container.connectRoom();
        room.emitTelemetryEvent('sink.call', attributes: {'e2e.marker': marker, 'call': 'a'});
        final publishing = room.localParticipant!.setMicrophoneEnabled(true);
        await acknowledgeNext(0, 'TR_first');
        final processor = _HeldProcessor('processor-$marker');
        await ((await publishing)!.track! as LocalAudioTrack).setProcessor(processor);
        final options = _ExpiringOptions(marker, appLog: appLog);
        final beforeSecond = addTracks();
        final second = room.localParticipant!.publishAudioTrack(
          await LocalAudioTrack.create(),
          publishOptions: options,
        );
        await acknowledgeNext(beforeSecond, 'TR_second');
        await second;
        final published = addTracks();
        final local = <LogRecord>[];
        final listening = logger.onRecord.listen(local.add);
        addTearDown(listening.cancel);

        // A full reconnect of A republishes both tracks; the first one's processor holds onPublish past A.
        final socket = ws.handlers;
        await room.sendSimulateScenario(fullReconnect: true);
        for (var i = 0; i < 200 && identical(socket, ws.handlers); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await container.answerJoin();
        await acknowledgeNext(published, 'TR_first');
        await processor.entered.future.timeout(const Duration(seconds: 5));
        await room.disconnect();
        final connecting = room.connect('wss://second.invalid', 'synthetic');
        await container.answerJoin();
        await connecting;
        room.emitTelemetryEvent('sink.call', attributes: {'e2e.marker': marker, 'call': 'b'});
        final onB = addTracks();
        options.expired = true; // A's saved options for the second track no longer read
        processor.release.complete();
        Iterable<LogRecord> failures() => local.where((r) => r.message.startsWith('Failed to re-publish'));
        for (var i = 0; i < 200 && failures().length < 2; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        room.emitTelemetryEvent('sink.end.$marker');
        final logs = await exported(['custom.sink.end.$marker']);
        final spans = OtlpFile(collectorOutput, since: since).spans;

        expect(failures().map((r) => r.error), [isA<StateError>(), isA<StateError>()], reason: 'the app sees both');
        expect(failures().first.message, contains('processor-$marker'));
        expect(failures().last.message, contains('expired-$marker'));
        expect(addTracks(), onB, reason: 'B never sent an AddTrack');
        String traceOf(String call) =>
            logs.singleWhere((l) => l.eventName == 'custom.sink.call' && l.attributes['call'] == call).traceId;
        final b = traceOf('b');
        expect(traceOf('a'), isNot(b), reason: 'each connect is its own call');
        expect(spans.where((s) => s.name == 'lk.publish' && s.traceId == b), isEmpty, reason: 'B published nothing');
        // A's records, on whatever trace or process they could have landed: matched by their own time.
        final stale = [...failures(), ...local.where((r) => r.message == 'options-$marker')];
        expect(stale, hasLength(appLog ? 3 : 2));
        for (final record in stale) {
          final time = record.time.microsecondsSinceEpoch * 1000;
          expect(logs.where((l) => l.timeNanos == time), isEmpty, reason: 'A ended: "${record.message}" is dropped');
        }
        expect(File(collectorOutput).readAsStringSync(), isNot(contains('processor-$marker')));
      },
    );
  }

  test('a publish under another Room\'s call or this call opens its span here', skip: skip, () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const webrtc = MethodChannel('FlutterWebRTC.Method');
    var microphones = 0;
    messenger.setMockMethodCallHandler(webrtc, (call) async {
      if (call.method == 'getRtpReceiverCapabilities') {
        return {'codecs': [], 'headerExtensions': [], 'fecMechanisms': []};
      }
      if (call.method != 'getUserMedia') return null;
      final id = 'mic-${++microphones}';
      return {
        'streamId': 'local_stream',
        'audioTracks': [
          {'id': id, 'label': id, 'kind': 'audio', 'enabled': true},
        ],
        'videoTracks': [],
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(webrtc, null));
    resetMockDataChannels();
    final container = E2EContainer();
    addTearDown(container.dispose);
    final other = Room(); // another Room's call, never connected
    addTearDown(other.dispose);
    final room = container.room;
    final ws = container.wsConnector;
    int addTracks() => ws.sentData.map(lk_rtc.SignalRequest.fromBuffer).where((r) => r.hasAddTrack()).length;
    Future<void> publishUnder(RoomTelemetry? call, String sid) async {
      final before = addTracks();
      final publishing = call.runInCall(
        () async => room.localParticipant!.publishAudioTrack(await LocalAudioTrack.create()),
      );
      for (var i = 0; i < 200 && addTracks() <= before; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final request = ws.sentData.map(lk_rtc.SignalRequest.fromBuffer).lastWhere((r) => r.hasAddTrack());
      ws.onData(
        lk_rtc.SignalResponse(
          trackPublished: lk_rtc.TrackPublishedResponse(
            cid: request.addTrack.cid,
            track: lk_models.TrackInfo(sid: sid, type: lk_models.TrackType.AUDIO),
          ),
        ).writeToBuffer(),
      );
      await publishing.timeout(const Duration(seconds: 5));
    }

    await container.connectRoom();
    room.emitTelemetryEvent('sink.call', attributes: {'e2e.marker': marker});
    await publishUnder(other.telemetry, 'TR_other'); // an app handler of the other Room publishes here
    await publishUnder(room.telemetry, 'TR_current'); // a handler of this call
    room.emitTelemetryEvent('sink.end.$marker');
    final logs = await exported(['custom.sink.end.$marker']);
    final trace = logs.singleWhere((l) => l.eventName == 'custom.sink.call').traceId;
    Iterable<OtlpSpan> publishes() =>
        OtlpFile(collectorOutput, since: since).spans.where((s) => s.name == 'lk.publish');
    for (var i = 0; i < 50 && publishes().length < 2; i++) {
      await ffi.telemetryFlush();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(publishes().map((s) => (s.traceId, s.attributes['lk.outcome'])), [(trace, 'ok'), (trace, 'ok')]);
  });

  test('SDK warnings about server and platform text export a fixed body', skip: skip, () async {
    final container = E2EContainer();
    addTearDown(container.dispose);
    // Platform calls answer nothing, except a microphone that cannot open, in the platform's words.
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in [const MethodChannel('livekit_client'), const MethodChannel('FlutterWebRTC.Method')]) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getMicrophoneMuteMode') throw PlatformException(code: 'unavailable');
        if (call.method == 'ensureMicrophoneAccess' || call.method == 'getUserMedia') {
          throw PlatformException(code: 'permission', message: 'mic-$marker');
        }
        if (call.method == 'getRtpReceiverCapabilities') {
          return {'codecs': [], 'headerExtensions': [], 'fecMechanisms': []};
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    final app = <LogRecord>[];
    final listening = logger.onRecord.listen(app.add);
    addTearDown(listening.cancel);
    await container.connectRoom();

    // The server acknowledges the publish with a codec the SDK does not know.
    final track = LocalVideoTrack(
      TrackSource.camera,
      FakeMediaStream('stream'),
      FakeMediaStreamTrack(id: 'video', kind: 'video'),
      const CameraCaptureOptions(),
    );
    final publishing = container.room.localParticipant!.publishVideoTrack(track).then<Object?>((_) => null);
    lk_rtc.AddTrackRequest? request;
    for (var i = 0; i < 100 && request == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      request = container.wsConnector.sentData
          .map(lk_rtc.SignalRequest.fromBuffer)
          .where((r) => r.hasAddTrack())
          .firstOrNull
          ?.addTrack;
    }
    container.wsConnector.onData(
      lk_rtc.SignalResponse(
        trackPublished: lk_rtc.TrackPublishedResponse(
          cid: request!.cid,
          track: lk_models.TrackInfo(
            sid: 'TR_video',
            type: lk_models.TrackType.VIDEO,
            codecs: [lk_models.SimulcastCodecInfo(mimeType: 'video/codec-$marker')],
          ),
        ),
      ).writeToBuffer(),
    );
    await publishing.timeout(const Duration(seconds: 5));

    expect(await Native.getMicrophoneMuteMode(), isNull);
    container.wsConnector.onError(StateError('socket unavailable'));

    // The microphone cannot open: the platform's text names the reason.
    unawaited(container.room.preConnectAudioBuffer.agentReadyFuture.then<void>((_) {}, onError: (_) {}));
    await expectLater(container.room.withPreConnectAudio(() async => true), throwsA(anything));
    container.room.emitTelemetryEvent('sink.end.$marker'); // the Room's records
    logger.warning('end-$marker'); // the process's: preconnect and publish run in the app's zone
    final logs = await exported(['custom.sink.end.$marker', 'end-$marker']);

    final app0 = app.map((r) => r.message).join('\n');
    expect(app0, contains('getMicrophoneMuteMode did throw PlatformException'));
    expect(app0, contains('received websocket error Bad state: socket unavailable'));
    for (final body in ['getMicrophoneMuteMode failed', 'Signal socket error']) {
      expect(logs.where((l) => l.body == body && l.severity == 13), hasLength(1));
    }
    expect(app0, contains('Video codec not supported: codec-$marker'), reason: 'the app sees the details');
    expect(app0, contains('[Preconnect audio] failed to create local track: '));
    expect(app0, contains('mic-$marker'));
    expect(logs.where((l) => l.body == 'Video codec not supported' && l.severity == 13), hasLength(1));
    expect(
      logs.where((l) => (l.body ?? '').startsWith('[Preconnect audio] failed to create local track (')),
      [isA<OtlpLog>().having((l) => l.severity, 'severity', 17)],
      reason: 'an error, as the app sees it',
    );
    final text = File(collectorOutput).readAsStringSync();
    expect(text, isNot(contains('codec-$marker')));
    expect(text, isNot(contains('mic-$marker')));
  });

  for (final (method, body) in [
    ('getTransceivers', 'Failed to list the video receivers to exclude flexfec-03'),
    ('getRtpReceiverCapabilities', 'Failed to read the video receiver capabilities to exclude flexfec-03'),
    ('setCodecPreferences', 'Failed to exclude flexfec-03 from a video receiver'),
  ]) {
    test('FlexFEC warning from $method keeps native detail local', skip: skip, () async {
      final error = PlatformException(code: 'native', message: '$method-$marker');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const webrtc = MethodChannel('FlutterWebRTC.Method');
      messenger.setMockMethodCallHandler(webrtc, (call) async {
        if (call.method != 'getRtpReceiverCapabilities') return null;
        if (call.method == method) throw error;
        return {
          'codecs': [
            {'mimeType': 'video/VP8', 'clockRate': 90000},
          ],
          'headerExtensions': [],
          'fecMechanisms': [],
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(webrtc, null));
      final container = E2EContainer(
        roomOptions: const RoomOptions(enableFlexFec: false),
        peerConnectionCreate: (_, [Map<String, dynamic>? constraints]) async => _FailingReceiverPeerConnection(error),
      );
      addTearDown(container.dispose);
      final warning = logger.onRecord.firstWhere((r) => r.message.startsWith(body));
      // A dual-PC offer enumerates receivers. A single-PC server requests new video transceivers.
      final singlePC = method != 'getTransceivers';
      await container.connectRoom(singlePeerConnection: singlePC);
      if (singlePC) {
        container.wsConnector.onData(
          lk_rtc.SignalResponse(
            mediaSectionsRequirement: lk_rtc.MediaSectionsRequirement(numVideos: 1),
          ).writeToBuffer(),
        );
      }
      final record = await warning.timeout(const Duration(seconds: 5));
      expect(record.level, Level.WARNING);
      expect(record.message, '$body: $error');
      container.room.emitTelemetryEvent('sink.end.$marker');
      final logs = await exported(['custom.sink.end.$marker']);
      expect(logs.where((l) => l.body == body && l.severity == 13), hasLength(1));
      expect(File(collectorOutput).readAsStringSync(), isNot(contains('$method-$marker')));
    });
  }

  test('capture follows the SDK logger across an app\'s logger reconfiguration', skip: skip, () async {
    final hierarchical = hierarchicalLoggingEnabled;
    final rootLevel = Logger.root.level;
    addTearDown(() {
      Logger.root.clearListeners();
      logger.clearListeners();
      hierarchicalLoggingEnabled = hierarchical;
      Logger.root.level = rootLevel;
    });
    final app = <String>[];

    // The default: the SDK logger's records are the root logger's. The app swaps its root listener.
    Logger.root.level = Level.ALL;
    logger.warning('root-before-$marker');
    Logger.root.clearListeners();
    Logger.root.onRecord.listen((r) => app.add(r.message));
    logger.warning('root-after-$marker'); // the same turn

    // A level of the SDK's own: it clears and listens on its own logger.
    setLoggingLevel(LoggerLevel.kWARNING);
    logger.warning('own-before-$marker');
    logger.clearListeners();
    logger.onRecord.listen((r) => app.add(r.message));
    logger.warning('own-after-$marker'); // the same turn
    Logger('livekit').warning('raw-$marker'); // the app's own warning on the SDK's logger, raw
    logger.info('info-$marker'); // below WARNING: never exported
    setLoggingLevel(LoggerLevel.kSEVERE);
    logger.warning('filtered-$marker'); // the console level drops it, telemetry does not
    logger.severe('end-$marker');
    await Future<void>.delayed(Duration.zero);
    final logs = await exported(['end-$marker']);

    for (final name in ['root-before', 'root-after', 'own-before', 'own-after', 'raw', 'filtered', 'end']) {
      expect(logs.where((l) => l.body == '$name-$marker'), hasLength(1), reason: '$name exactly once');
    }
    expect(logs.where((l) => l.body == 'info-$marker'), isEmpty);
    expect(app, containsAll(['root-after-$marker', 'own-after-$marker', 'raw-$marker', 'end-$marker']));
    expect(app, isNot(contains('filtered-$marker')), reason: 'the app keeps its level');
  });

  test('capture keeps genuine SDK records across flat and hierarchical logging', skip: skip, () async {
    final hierarchical = hierarchicalLoggingEnabled;
    addTearDown(() {
      Logger.root.clearListeners();
      logger.clearListeners();
      hierarchicalLoggingEnabled = hierarchical;
    });
    setLoggingLevel(LoggerLevel.kWARNING); // the SDK's own level: hierarchical
    final room = Room();
    addTearDown(room.dispose);
    await room.disconnect(); // closes the engine: every later disconnect warns
    final app = <LogRecord>[];
    Logger.root.onRecord.listen(app.add); // the root logger gets the SDK's records either way

    for (final flat in [true, false, true]) {
      hierarchicalLoggingEnabled = !flat;
      await room.disconnect(); // 'Engine is already closed'
      logger.severe('error-$flat-$marker');
    }
    hierarchicalLoggingEnabled = true;
    logger.severe('end-$marker'); // control: the hierarchical SDK logger's own stream
    final logs = await exported(['end-$marker']);

    final warnings = app.where((r) => r.message == 'Engine is already closed').toList();
    expect(warnings, hasLength(3), reason: 'one per phase, at the app');
    for (final warning in warnings) {
      final time = warning.time.microsecondsSinceEpoch * 1000; // the exported record is this one
      final exported = logs.where((l) => l.body == warning.message && l.timeNanos == time && l.severity == 13);
      expect(exported, hasLength(1), reason: 'the SDK warning the app saw, exported once');
    }
    for (final flat in [true, false]) {
      expect(logs.where((l) => l.body == 'error-$flat-$marker' && l.severity == 17), hasLength(flat ? 2 : 1));
    }
  });
}

/// An app processor whose `onPublish` waits for [release], then throws.
class _HeldProcessor implements TrackProcessor<AudioProcessorOptions> {
  _HeldProcessor(this.text);
  final String text;
  final entered = Completer<void>(), release = Completer<void>();

  @override
  String get name => 'held';
  @override
  Future<void> init(AudioProcessorOptions options) async {}
  @override
  Future<void> restart(AudioProcessorOptions options) async {}
  @override
  Future<void> destroy() async {}
  @override
  Future<void> onPublish(Room room) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    throw StateError(text);
  }

  @override
  Future<void> onUnpublish() async {}
  @override
  rtc.MediaStreamTrack? get processedTrack => null;
}

/// Saved publish options that stop reading once [expired]; with [appLog], the app logs a warning first.
class _ExpiringOptions extends AudioPublishOptions {
  _ExpiringOptions(this.marker, {required this.appLog});
  final String marker;
  final bool appLog;
  bool expired = false;

  @override
  String? get name {
    if (!expired) return 'second';
    if (appLog) logger.warning('options-$marker');
    throw StateError('expired-$marker');
  }
}

class _FailingReceiverPeerConnection extends MockPeerConnection {
  _FailingReceiverPeerConnection(this.error);
  final PlatformException error;

  @override
  Future<List<rtc.RTCRtpTransceiver>> getTransceivers() async => throw error;

  @override
  Future<rtc.RTCRtpTransceiver> addTransceiver({
    rtc.MediaStreamTrack? track,
    rtc.RTCRtpMediaType? kind,
    rtc.RTCRtpTransceiverInit? init,
  }) async => _FailingReceiverTransceiver(error);
}

class _FailingReceiverTransceiver extends MockRtpTransceiver {
  _FailingReceiverTransceiver(this.error) : super(MockRtpSender(null));
  final PlatformException error;

  @override
  Future<void> setCodecPreferences(List<rtc.RTCRtpCodecCapability> codecs) async => throw error;
}
