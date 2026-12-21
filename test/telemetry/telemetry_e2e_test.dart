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

/// End to end through the Rust core into a local OpenTelemetry collector: the SDK's mock signal
/// and peer connection, and `otelcol-contrib --config test/telemetry/otelcol.yaml`, which writes
/// every OTLP request as a JSON line. The core reads `LK_TELEMETRY_ENDPOINT` when the pipeline
/// starts, so the story runs only with it set (`LK_TELEMETRY_ENDPOINT=http://127.0.0.1:4319
/// flutter test test/telemetry/`). Without it the story skips locally and fails on CI (`CI` set);
/// a set endpoint with no collector behind it always fails. The pipeline is process-wide, hence
/// one story.
@TestOn('vm')
@Timeout(Duration(seconds: 90))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:logging/logging.dart' show Level, Logger, LogRecord;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/audio/audio_frame_capture_native.dart';
import 'package:livekit_client/src/core/transport.dart';
import 'package:livekit_client/src/e2ee/decrypt_failure_log.dart';
import 'package:livekit_client/src/ffi/ffi_io.dart' as ffi;
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/disposable.dart';
import 'package:livekit_client/src/support/http_client.dart' show sdkHttpClientFactoryForTesting;
import 'package:livekit_client/src/support/native.dart';
import 'package:livekit_client/src/support/websocket/io.dart';
import 'package:livekit_client/src/telemetry/telemetry.dart' show RoomTelemetryZone;
import 'package:livekit_client/src/telemetry/telemetry_io.dart' show exportTimeout, sendExport, storageDirectory;
import 'package:livekit_client/src/types/internal.dart';
import '../core/signal_client_test.dart';
import '../mock/datachannel_mock.dart';
import '../mock/e2e_container.dart';
import '../mock/e2ee_fake_manager.dart';
import '../mock/media_stream_mock.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/test_data.dart';

/// What the file collector writes: test/telemetry/otelcol.yaml's path, or `LK_TELEMETRY_OTLP_FILE`
/// for a collector of your own (another port, another file).
final collectorOutput = Platform.environment['LK_TELEMETRY_OTLP_FILE'] ?? '/tmp/livekit-telemetry-otlp.jsonl';

Future<void> main() async {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  // The test binding answers every HttpClient request with a 400; the transport needs the real
  // collector (and the transport tests their local servers).
  HttpOverrides.global = null;

  final endpoint = Platform.environment['LK_TELEMETRY_ENDPOINT'];
  final skip = endpoint == null && !Platform.environment.containsKey('CI') ? 'LK_TELEMETRY_ENDPOINT is not set' : null;

  test('a call, from connect to opt-out, reaches the collector', skip: skip, () async {
    expect(endpoint, isNotNull, reason: 'CI runs the story against its collector: set LK_TELEMETRY_ENDPOINT');
    expect(await _reachable(Uri.parse(endpoint!)), isTrue, reason: 'no collector at $endpoint');
    final start = DateTime.now().microsecondsSinceEpoch * 1000;
    final marker = 'e2e-${DateTime.now().microsecondsSinceEpoch}';
    resetMockDataChannels();
    // What the app's logger receives, to compare its levels with the export's.
    final appLog = <LogRecord>[];
    final appLogSubscription = logger.onRecord.listen(appLog.add);
    addTearDown(appLogSubscription.cancel);

    final container = E2EContainer();
    final room = container.room;
    final ws = container.wsConnector;
    expect(room.telemetry, isNotNull, reason: 'the native library is bundled and the pipeline installed');
    // Process-level records (device state, warnings outside a Room) are this run's when they share
    // the trace of this marker: every process, and every run, has its own process trace.
    logger.warning('e2e process $marker');

    // The app's URL, with a private path, in connect diagnostics: a failed connect, a failed
    // prepareConnection and a failed socket dial each keep it in the app's log. The Cloud URL makes
    // the Room look up regions: a local stand-in answers 403 with a body of the server's own.
    final urlSentinel = 'private-path-$marker';
    final regionBodySentinel = 'region-body-$marker';
    sdkHttpClientFactoryForTesting = (_) => MockClient(
      (request) async => request.url.path == '/settings/regions'
          ? http.Response('{"error": "$regionBodySentinel"}', 403)
          : throw http.ClientException('no network in this test', request.url),
    );
    final failedConnect = E2EContainer();
    final dialError = CertificatePinningException('mock signal failure', host: 'e2e-region.livekit.cloud');
    failedConnect.wsConnector.connectError = dialError;
    failedConnect.room.emitTelemetryEvent('e2e.failed_connect', attributes: {'e2e.marker': marker});
    final regionDiagnostic = logger.onRecord.firstWhere((r) => r.message.contains('could not fetch region settings'));
    await expectLater(
      failedConnect.room.connect('ws://e2e-region.livekit.cloud/$urlSentinel', token),
      throwsA(same(dialError)),
    );
    expect((await regionDiagnostic.timeout(const Duration(seconds: 5))).message, contains(regionBodySentinel));
    sdkHttpClientFactoryForTesting = null;
    final prepared = logger.onRecord.firstWhere((r) => r.message.contains('could not prepare connection'));
    await failedConnect.room.prepareConnection('http://127.0.0.1:1/$urlSentinel', token);
    expect((await prepared.timeout(const Duration(seconds: 5))).message, contains(urlSentinel));
    await failedConnect.dispose();
    await expectLater(LiveKitWebSocketIO.connect(Uri.parse('ws://127.0.0.1:1/$urlSentinel')), throwsA(anything));
    // Someone published before this Room joined: with autoSubscribe the join is the intent.
    final early = lk_models.ParticipantInfo(
      sid: 'PA_early',
      identity: 'early',
      state: lk_models.ParticipantInfo_State.ACTIVE,
      tracks: [
        lk_models.TrackInfo(sid: 'TR_early', type: lk_models.TrackType.AUDIO),
        lk_models.TrackInfo(sid: 'TR_attached', type: lk_models.TrackType.VIDEO),
      ],
    );
    room.setTelemetryAttribute('app.call_id', marker);
    final attachOrder = <String>[];
    room.events.on<TrackSubscribedEvent>((event) {
      if (event.publication.sid == 'TR_attached') attachOrder.add('attached');
    });
    room.events.on<RoomConnectedEvent>((_) => attachOrder.add('connected'));
    container.client.events.once<SignalConnectedEvent>((_) {
      mockInboundTracks['TR_attached'] = 'video';
      container.engine.events.emit(
        EngineTrackAddedEvent(
          track: FakeMediaStreamTrack(id: 'TR_attached', kind: 'video'),
          stream: FakeMediaStream('PA_early|queued_stream'),
          receiver: null,
        ),
      );
    });
    await container.connectRoom(otherParticipants: [early]);
    expect(attachOrder, ['attached', 'connected']);
    // A data channel label comes from the remote peer.
    // The server opens it on the subscriber: two peer connections only.
    final labelSentinel = 'label-$marker';
    final dualPC = !container.isSinglePeerConnectionPath;
    if (dualPC) {
      container.engine.subscriber!.pc.onDataChannel!(MockDataChannel(77, labelSentinel));
      // A current server opens `_data_track` on every connect, and this SDK does not support data tracks yet.
      container.engine.subscriber!.pc.onDataChannel!(MockDataChannel(78, '_data_track'));
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    mockInboundTracks['TR_early'] = 'audio';
    container.engine.events.emit(
      EngineTrackAddedEvent(
        track: FakeMediaStreamTrack(id: 'TR_early', kind: 'audio'),
        stream: FakeMediaStream('PA_early|early_stream'),
        receiver: null,
      ),
    );
    await room.events.waitFor<TrackSubscribedEvent>(duration: const Duration(seconds: 2));

    // A track unpublished before any media arrived: its subscribe is cancelled.
    lk_rtc.SignalResponse update(List<lk_models.TrackInfo> tracks) => lk_rtc.SignalResponse(
      update: lk_rtc.ParticipantUpdate(participants: [early.deepCopy()..tracks.addAll(tracks)]),
    );
    ws.onData(update([lk_models.TrackInfo(sid: 'TR_gone', type: lk_models.TrackType.VIDEO)]).writeToBuffer());
    await room.events.waitFor<TrackPublishedEvent>(duration: const Duration(seconds: 2));
    ws.onData(update(const []).writeToBuffer());
    await room.events.waitFor<TrackUnpublishedEvent>(duration: const Duration(seconds: 2));

    // A correlation attribute is on the records after it is set, and off them after it is removed.
    room.setTelemetryAttribute('app.removed', marker);
    room.emitTelemetryEvent('e2e.attribute_set', attributes: {'e2e.marker': marker});
    room.setTelemetryAttribute('app.removed', null);
    room.emitTelemetryEvent('e2e.attribute_removed', attributes: {'e2e.marker': marker});

    // Publish a microphone through the mock peer connection: the SDK sends AddTrack and waits for
    // the server's TrackPublished answer. Publishing it again fails: an `lk.publish` error.
    await expectLater(LocalAudioTrack.create(), throwsA(anything));
    const channel = MethodChannel('FlutterWebRTC.Method');
    final messenger = binding.defaultBinaryMessenger;
    Map<String, Object> mediaTrack(String id, String kind) => {'id': id, 'label': id, 'kind': kind, 'enabled': true};
    // The native data packet decrypt: it fails with a private text while `decryptFails` is set.
    final decryptSentinel = 'decrypt-$marker';
    var decryptFails = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getSources') return {'sources': []};
      if (call.method == 'createDataPacketCryptor') return {'dataCryptorId': 'e2e'};
      if (call.method == 'dataPacketCryptorDecrypt') {
        if (decryptFails) throw PlatformException(code: 'decrypt', message: decryptSentinel);
        return {
          'data': lk_models.EncryptedPacketPayload(user: lk_models.UserPacket(payload: [1])).writeToBuffer(),
        };
      }
      if (call.method == 'getRtpReceiverCapabilities') {
        return {'codecs': [], 'headerExtensions': [], 'fecMechanisms': []};
      }
      if (call.method == 'getDisplayMedia') {
        return {
          'streamId': 'display',
          'audioTracks': [mediaTrack('screen-audio', 'audio')],
          'videoTracks': [mediaTrack('screen-video', 'video')],
        };
      }
      if (call.method != 'getUserMedia') return null;
      final camera = call.arguments['constraints']['video'] != false;
      return {
        'streamId': 'local_stream',
        'audioTracks': [if (!camera) mediaTrack('mic-1', 'audio')],
        'videoTracks': [if (camera) mediaTrack('camera-1', 'video')],
      };
    });
    messenger.setMockMethodCallHandler(Native.channel, (call) async => true);
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(Native.channel, null);
    });
    Future<void> acknowledge(String cid, lk_models.TrackInfo info) async {
      bool requested() =>
          ws.sentData.map(lk_rtc.SignalRequest.fromBuffer).any((r) => r.hasAddTrack() && r.addTrack.cid == cid);
      for (var i = 0; i < 200 && !requested(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(requested(), isTrue, reason: 'publish request for $cid');
      ws.onData(
        lk_rtc.SignalResponse(
          trackPublished: lk_rtc.TrackPublishedResponse(cid: cid, track: info),
        ).writeToBuffer(),
      );
    }

    final local = room.localParticipant!;
    final publishing = local.setMicrophoneEnabled(true);
    await acknowledge('mic-1', localAudioTrack);
    final microphone = (await publishing)!;
    expect(microphone.sid, localAudioTrack.sid);
    final track = microphone.track! as LocalAudioTrack;
    await expectLater(local.publishAudioTrack(track), throwsA(isA<TrackPublishException>()));
    final camera = local.setCameraEnabled(true);
    await acknowledge(
      'camera-1',
      lk_models.TrackInfo(sid: 'TR_camera', type: lk_models.TrackType.VIDEO, source: lk_models.TrackSource.CAMERA),
    );
    expect((await camera)?.sid, 'TR_camera');
    // Enabling an already published source only unmutes it.
    await local.setCameraEnabled(true);
    final screen = local.setScreenShareEnabled(true, captureScreenAudio: true);
    await acknowledge(
      'screen-video',
      lk_models.TrackInfo(
        sid: 'TR_screen',
        type: lk_models.TrackType.VIDEO,
        source: lk_models.TrackSource.SCREEN_SHARE,
      ),
    );
    await acknowledge(
      'screen-audio',
      lk_models.TrackInfo(
        sid: 'TR_screen_audio',
        type: lk_models.TrackType.AUDIO,
        source: lk_models.TrackSource.SCREEN_SHARE_AUDIO,
      ),
    );
    expect((await screen)?.sid, 'TR_screen');

    // A handler exception contains application text. It stays available to local diagnostics.
    final privateMarker = 'handler-$marker';
    final diagnostic = logger.onRecord.firstWhere((record) => record.message.contains(privateMarker));
    room.registerRpcMethod(privateMarker, (_) async => throw StateError(privateMarker));
    await expectLater(
      room.localParticipant!.performRpc(
        PerformRpcParams(destinationIdentity: room.localParticipant!.identity, method: privateMarker, payload: ''),
      ),
      throwsA(isA<RpcError>()),
    );
    expect((await diagnostic).message, contains(privateMarker));

    final streamDiagnostic = logger.onRecord.firstWhere((record) => record.message.contains(privateMarker));
    room.registerTextStreamHandler('failing-handler', (_, _) => throw StateError(privateMarker));
    await local.sendText('hello', options: SendTextOptions(topic: 'failing-handler'));
    expect((await streamDiagnostic.timeout(const Duration(seconds: 5))).message, contains(privateMarker));

    // More app and remote text that stays in the app's log: a dispose func of the app that throws,
    // an RPC request stream whose version the SDK does not know, and an SDK warning's error object.
    final disposeSentinel = 'dispose-$marker';
    final disposeDiagnostic = logger.onRecord.firstWhere((r) => r.message.contains(disposeSentinel));
    await (_Disposable()..onDispose(() async => throw StateError(disposeSentinel))).dispose();
    expect((await disposeDiagnostic.timeout(const Duration(seconds: 5))).error, isA<StateError>());
    final versionSentinel = 'version-$marker';
    final versionDiagnostic = logger.onRecord.firstWhere((r) => r.message.contains(versionSentinel));
    await local.sendText(
      '{}',
      options: SendTextOptions(
        topic: kRpcRequestTopic,
        attributes: {
          kRpcAttrRequestId: 'request-$marker',
          kRpcAttrMethod: 'method',
          kRpcAttrResponseTimeoutMs: '1000',
          kRpcAttrVersion: versionSentinel,
        },
      ),
    );
    await versionDiagnostic.timeout(const Duration(seconds: 5));
    final errorSentinel = 'error-$marker';
    logger.warning('an SDK warning with an error object', StateError(errorSentinel));

    // Subscribe: a remote participant joins and publishes (autoSubscribe: the intent) and its track
    // arrives. Its media starts 2.5 s later: until then the core reads stats every second, which
    // counts the four published tracks' growing outbound bytes past their baseline.
    ws.onData(participantJoinResponse.writeToBuffer());
    container.engine.events.emit(
      EngineTrackAddedEvent(
        track: FakeMediaStreamTrack(id: remoteAudioTrack.sid, kind: 'audio'),
        stream: FakeMediaStream('${remoteParticipantData.sid}|remote_stream'),
        receiver: null,
      ),
    );
    await room.events.waitFor<TrackSubscribedEvent>(duration: const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    mockInboundTracks[remoteAudioTrack.sid] = 'audio'; // the mock reports growing inbound bytes
    await Future<void>.delayed(const Duration(seconds: 2)); // first media, at the core's 1 s polls

    // A warning from one of the Room's own handlers, with no span open: the Room's session.
    ws.onData(
      lk_rtc.SignalResponse(
        streamStateUpdate: lk_rtc.StreamStateUpdate(
          streamStates: [
            lk_rtc.StreamStateInfo(participantSid: marker, trackSid: 'TR_nobody', state: lk_rtc.StreamState.ACTIVE),
          ],
        ),
      ).writeToBuffer(),
    );
    room.emitTelemetryEvent('e2e.checkpoint', attributes: {'e2e.marker': marker});

    // The server moves the participant to another room: what follows carries the new identity.
    ws.onData(
      lk_rtc.SignalResponse(
        roomMoved: lk_rtc.RoomMovedResponse(
          room: lk_models.Room(sid: 'RM_moved', name: 'moved_room'),
          participant: localParticipantData,
          token: 'moved-$token',
        ),
      ).writeToBuffer(),
    );
    await room.events.waitFor<RoomMovedEvent>(duration: const Duration(seconds: 2));
    room.emitTelemetryEvent('e2e.moved', attributes: {'e2e.marker': marker});

    // A native description error reaches both the transport and its negotiation caller.
    final transportDetail = 'mock-description-$marker';
    final rejecting = await Transport.create(
      (_, [Map<String, dynamic>? constraints]) async => _RejectedDescription(transportDetail),
      connectOptions: const ConnectOptions(),
    );
    final reported = Completer<Object>();
    rejecting.onOffer = (_, _) {};
    rejecting.onNegotiationError = reported.complete;
    await room.telemetry.runInCall(() async {
      await rejecting.setRemoteDescription(rtc.RTCSessionDescription('v=0', 'offer'));
      rejecting.negotiate(null);
      final error = await reported.future.timeout(const Duration(seconds: 5));
      expect(error, isA<NegotiationError>().having((e) => e.message, 'local error detail', contains(transportDetail)));
    });
    await rejecting.dispose();

    // Inventory changes leave speaker selected. Only the native active-route callback counts.
    const speaker = MediaDevice('speaker', 'Speaker', 'audiooutput', null);
    const headset = MediaDevice('headset', 'Headphones', 'audiooutput', null);
    Hardware.instance.selectedAudioOutput = speaker;
    Hardware.instance.onDeviceChange
      ..add([speaker])
      ..add([speaker, headset]);
    await Future<void>.delayed(Duration.zero);
    await messenger.handlePlatformMessage(
      Native.channel.name,
      Native.channel.codec.encodeMethodCall(const MethodCall('onAudioRouteChanged', ['wiredHeadset'])),
      (_) {},
    );

    // Device changes a host never makes on its own.
    binding
      ..handleAppLifecycleStateChanged(AppLifecycleState.paused)
      ..handleAppLifecycleStateChanged(AppLifecycleState.resumed)
      ..handleMemoryPressure();

    // A quick reconnect: the socket drops, the SDK resumes, the server answers.
    final handlers = ws.handlers;
    ws.onDispose();
    for (var i = 0; i < 200 && identical(ws.handlers, handlers); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(isResumeUri(ws.uri!), isTrue, reason: 'a resume, not a re-join');
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));

    // A server-refreshed token is taken over without a hiccup.
    ws.onData(lk_rtc.SignalResponse(refreshToken: 'refreshed-$token').writeToBuffer());

    // The client hangs up: the server acknowledges with a Leave.
    final disconnecting = room.disconnect();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    ws.onData(
      lk_rtc.SignalResponse(
        leave: lk_rtc.LeaveRequest(
          reason: lk_models.DisconnectReason.CLIENT_INITIATED,
          action: lk_rtc.LeaveRequest_Action.DISCONNECT,
        ),
      ).writeToBuffer(),
    );
    await disconnecting;
    await container.dispose();
    mockInboundTracks.clear();

    // A server-directed escalation interrupts a running resume without consuming a retry.
    resetMockDataChannels();
    final retry = E2EContainer();
    await retry.connectRoom();
    retry.room.emitTelemetryEvent('e2e.escalation', attributes: {'e2e.marker': marker});
    final retryWs = retry.wsConnector;
    Future<void> waitForSocket(Object? previous) async {
      for (var i = 0; i < 200 && identical(previous, retryWs.handlers); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(identical(previous, retryWs.handlers), isFalse);
    }

    // The full reconnect republishes a microphone whose app processor throws in onPublish: the app's
    // log keeps the text, telemetry gets a fixed body with the error's type, in this Room's trace.
    final processorSentinel = 'processor-$marker';
    int addTracks() => retryWs.sentData.map(lk_rtc.SignalRequest.fromBuffer).where((r) => r.hasAddTrack()).length;
    Future<void> acknowledgeNext(int before, lk_models.TrackInfo info) async {
      for (var i = 0; i < 200 && addTracks() <= before; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(addTracks(), greaterThan(before), reason: 'publish request ${before + 1}');
      final request = retryWs.sentData.map(lk_rtc.SignalRequest.fromBuffer).lastWhere((r) => r.hasAddTrack());
      retryWs.onData(
        lk_rtc.SignalResponse(
          trackPublished: lk_rtc.TrackPublishedResponse(cid: request.addTrack.cid, track: info),
        ).writeToBuffer(),
      );
    }

    final retryMicrophone = lk_models.TrackInfo(
      sid: 'TR_retry_microphone',
      type: lk_models.TrackType.AUDIO,
      source: lk_models.TrackSource.MICROPHONE,
    );
    final retryPublishing = retry.room.localParticipant!.setMicrophoneEnabled(true);
    await acknowledgeNext(0, retryMicrophone);
    await ((await retryPublishing)!.track! as LocalAudioTrack).setProcessor(_ThrowingProcessor(processorSentinel));
    final publishedBefore = addTracks();
    final republishFailure = logger.onRecord.firstWhere((r) => r.message.startsWith('Failed to re-publish'));

    final original = retryWs.handlers;
    retryWs.onDispose();
    await waitForSocket(original);
    expect(isResumeUri(retryWs.uri!), isTrue);
    final quick = retryWs.handlers;
    retryWs.onData(
      lk_rtc.SignalResponse(leave: lk_rtc.LeaveRequest(action: lk_rtc.LeaveRequest_Action.RECONNECT)).writeToBuffer(),
    );
    await waitForSocket(quick);
    expect(isResumeUri(retryWs.uri!), isFalse);
    final rejoined = retry.room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    await retry.answerJoin();
    await acknowledgeNext(publishedBefore, retryMicrophone);
    final republished = await republishFailure.timeout(const Duration(seconds: 5));
    expect(republished.message, contains(processorSentinel));
    expect(republished.error, isA<StateError>());
    await rejoined;
    await retry.dispose();

    // Data packet decrypt failures in a Room of their own. The SDK's manager: a run of native errors
    // is one warning (the app's log keeps the text, telemetry gets the type), a decrypted packet
    // ends the run, the next failure warns again. Then a manager that returns null without an
    // error: the engine warns, also once per run.
    resetMockDataChannels();
    final crypto = E2EContainer();
    await crypto.connectRoom();
    crypto.room.emitTelemetryEvent('e2e.decrypt', attributes: {'e2e.marker': marker});
    Future<void> receiveEncrypted(int count, {String peer = 'remote'}) async {
      final reliable = findMockDataChannelByLabel('_reliable', requireListener: true)!;
      for (var i = 0; i < count; i++) {
        final packet = lk_models.DataPacket(
          kind: lk_models.DataPacket_Kind.RELIABLE,
          participantIdentity: peer,
          encryptedPacket: lk_models.EncryptedPacket(encryptedValue: [i], iv: List.filled(12, 0)),
        );
        reliable.onMessage!(rtc.RTCDataChannelMessage.fromBinary(packet.writeToBuffer()));
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    await receiveEncrypted(2);
    crypto.engine.setE2eeManager(null); // Same missing-manager episode.
    await receiveEncrypted(1);

    final e2ee = E2EEManager(TestE2EEManager().keyProvider, dcEncryptionEnabled: true);
    await e2ee.setup(crypto.room);
    crypto.engine.setE2eeManager(e2ee);
    await receiveEncrypted(3);
    await receiveEncrypted(1, peer: 'other'); // another peer's run warns on its own
    await receiveEncrypted(2);
    decryptFails = false;
    await receiveEncrypted(1);
    decryptFails = true;
    await receiveEncrypted(3);
    // A caller's scoped callback with app logging off: two failures still export one warning
    // in the call, while neither the private native detail nor the generic packet warning leaks.
    final previousLevel = Logger.root.level;
    try {
      Logger.root.level = Level.OFF;
      await crypto.room.telemetry.runInCall(() => receiveEncrypted(2, peer: 'scoped-$marker'));
    } finally {
      Logger.root.level = previousLevel;
    }
    crypto.engine.setE2eeManager(null);
    await receiveEncrypted(2);
    final nulling = NullingE2EEManager();
    await nulling.setup(crypto.room);
    crypto.engine.setE2eeManager(nulling);
    await receiveEncrypted(4);
    nulling.failing = false;
    await receiveEncrypted(1);
    nulling.failing = true;
    await receiveEncrypted(2);
    // More failing senders than the engine tracks, five rounds: one notice past the limit, not a
    // warning per packet, so a real SDK error after the burst still fits the export budget.
    crypto.engine.setE2eeManager(NullingE2EEManager());
    for (var round = 0; round < 5; round++) {
      for (var i = 0; i <= DecryptFailureLog.maxFailing; i++) {
        await receiveEncrypted(1, peer: 'churn-$i');
      }
    }
    // A sender that leaves with 8 failures in flight, 38 times, while a bystander leaves and a
    // custom manager's error reaches the caller: one warning per departure, not per packet, so the
    // real SDK error after the burst still fits the export budget. A staying sender keeps one run.
    const departures = 38;
    final gated = _GatedManager();
    crypto.engine.setE2eeManager(gated);
    await crypto.simulateRemoteParticipantJoin('stayer');
    final thrown = <Object>[];
    for (var departure = 0; departure < departures; departure++) {
      await crypto.simulateRemoteParticipantJoin('leaver');
      await crypto.simulateRemoteParticipantJoin('bystander');
      gated.gate = Completer<void>();
      await runZonedGuarded(() async {
        await receiveEncrypted(8, peer: 'leaver');
        await receiveEncrypted(1, peer: 'stayer');
        await receiveEncrypted(1, peer: 'thrower');
        await crypto.simulateRemoteParticipantDisconnect('leaver');
        await crypto.simulateRemoteParticipantDisconnect('bystander');
        gated.gate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }, (error, _) => thrown.add(error));
    }
    expect(thrown, hasLength(departures));
    expect(thrown, everyElement(same(gated.error)));
    expect(crypto.engine.decryptFailures.pendingSenders, 0);
    await crypto.dispose();
    await expectLater(LiveKitWebSocketIO.connect(Uri.parse('ws://127.0.0.1:1/after-burst')), throwsA(anything));

    // Malformed native audio frames: one exported warning per episode. A stream that
    // recovers warns again; failures between good frames do not start a new episode.
    const audioChannel = EventChannel('io.livekit.audio.renderer/channel-e2e');
    final goodFrame = {'sampleRate': 48000, 'channels': 1, 'data': Uint8List(4), 'commonFormat': 'int16'};
    final audioEvents = [
      for (var i = 0; i < 3; i++) {'sampleRate': 'audio-$i'},
      for (var i = 0; i < AudioFrameCaptureNative.recoveryFrames; i++) goodFrame,
      {'sampleRate': 48000, 'channels': 1},
      for (var i = 0; i < 10; i++) ...[
        {'sampleRate': 'audio-$i'},
        goodFrame,
      ],
    ];
    messenger.setMockStreamHandler(
      audioChannel,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          for (final event in audioEvents) {
            sink.success(event);
          }
        },
      ),
    );
    final audioCapture = AudioFrameCaptureNative();
    var audioFrames = 0;
    audioCapture.frameStream.listen((_) => audioFrames++);
    await audioCapture.start(
      track: FakeMediaStreamTrack(id: 'e2e-audio', kind: 'audio'),
      rendererId: 'e2e',
      sampleRate: 48000,
      channels: 1,
      format: AudioFormat.Int16,
    );
    for (var i = 0; i < 200 && audioFrames < AudioFrameCaptureNative.recoveryFrames + 10; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await audioCapture.stop();
    messenger.setMockStreamHandler(audioChannel, null);
    expect(audioFrames, AudioFrameCaptureNative.recoveryFrames + 10, reason: 'the good frames arrive');

    // A camera switch that fails: the call returns normally and warns. The device ID and the
    // platform text stay in the app's log.
    final cameraSentinel = 'camera-$marker';
    final cameraRoom = E2EContainer();
    await cameraRoom.connectRoom();
    final cameraOwner = cameraRoom.room.localParticipant!;
    cameraOwner.addTrackPublication(
      LocalTrackPublication<LocalVideoTrack>(
        participant: cameraOwner,
        info: lk_models.TrackInfo(sid: 'TR_switch', type: lk_models.TrackType.VIDEO),
        track: _FailingCamera(StateError(cameraSentinel)),
      ),
    );
    await cameraRoom.room.setVideoInputDevice(MediaDevice('device-$cameraSentinel', 'camera', 'videoinput', null));
    cameraOwner.trackPublications.remove('TR_switch');
    await cameraRoom.dispose();

    // Sends on a signal socket that is closing, before its stream completes: the first drop warns.
    final socketServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final socketPeer = Completer<WebSocket>();
    socketServer.listen((request) async => socketPeer.complete(await WebSocketTransformer.upgrade(request)));
    final droppingSocket = await LiveKitWebSocketIO.connect(Uri.parse('ws://127.0.0.1:${socketServer.port}/rtc'));
    final socketRemote = await socketPeer.future;
    socketRemote.listen((_) {});
    final socketClosing = droppingSocket.dispose();
    droppingSocket.send([1]);
    droppingSocket.send([2]);
    await socketClosing;
    await socketRemote.close();
    await socketServer.close(force: true);

    // A span failed with a thrown String: `error.type` is the type, never the text.
    resetMockDataChannels();
    final failing = E2EContainer();
    await failing.connectRoom();
    failing.room.emitTelemetryEvent('e2e.span_error', attributes: {'e2e.marker': marker});
    final stringSentinel = 'string-$marker';
    failing.room.telemetry!.reconnect(ClientDisconnectReason.reconnectRetry, null)!.fail(stringSentinel);
    await failing.dispose();

    // A connected Room across the opt-out: its event before it ships, the same event after it does not.
    resetMockDataChannels();
    final active = E2EContainer();
    await active.connectRoom();
    active.room.setTelemetryAttribute('app.call_id', 'active-$marker');
    active.room.emitTelemetryEvent('e2e.before_opt_out', attributes: {'e2e.marker': marker});

    await _flush();
    final stats = ffi.telemetryStats()!;
    expect(stats.cachedBatches, 0, reason: 'the whole call shipped: ${ffi.telemetryDiagnostics()}');
    expect(stats.dropped, 0, reason: ffi.telemetryDiagnostics());

    // Opt-out: what was not yet sent is deleted, nothing is collected afterwards.
    active.room.emitTelemetryEvent('e2e.pending', attributes: {'e2e.marker': marker});
    final optOutNanos = DateTime.now().microsecondsSinceEpoch * 1000;
    final purged = LiveKitClient.disableTelemetry();
    expect(Room().telemetry, isNull, reason: 'in effect at once: a Room created afterwards collects nothing');
    active.room.emitTelemetryEvent('e2e.after_opt_out', attributes: {'e2e.marker': marker});
    await purged;
    await Future<void>.delayed(const Duration(seconds: 2)); // the active Room's stats polls, if any
    await active.dispose();
    await ffi.telemetryFlush(); // waits for the background purge
    final cache = Directory(storageDirectory!);
    expect(cache.existsSync() ? cache.listSync() : const [], isEmpty, reason: 'the on-disk cache is purged');

    // What the collector stored, whatever its port: an endpoint that accepts and discards the
    // export leaves no rows for this call's marker, and the story fails.
    await Future<void>.delayed(const Duration(seconds: 2)); // the collector's file write
    expect(File(collectorOutput).existsSync(), isTrue, reason: 'no collector output at $collectorOutput');
    final otlp = OtlpFile(collectorOutput, since: start);
    final checkpoints = otlp.logs.where(
      (l) => l.eventName == 'custom.e2e.checkpoint' && l.attributes['e2e.marker'] == marker,
    );
    expect(checkpoints, hasLength(1), reason: 'the collector stored no rows for $marker in $collectorOutput');
    final checkpoint = checkpoints.single;
    bool marked(OtlpLog l, String event) => l.eventName == 'custom.e2e.$event' && l.attributes['e2e.marker'] == marker;
    // The region lookup belongs to the failed connect: exactly one warning, in that Room's own trace.
    final failedConnectTrace = otlp.logs.singleWhere((l) => marked(l, 'failed_connect')).traceId;
    final failedDial = otlp.spans.singleWhere((s) => s.traceId == failedConnectTrace && s.name == 'lk.connect');
    expect(failedDial.attributes, containsPair('error.type', 'CertificatePinningException'));
    expect(
      otlp.logs
          .where((l) => (l.body ?? '').startsWith('could not fetch region settings'))
          .map((l) => (l.traceId, l.severity, l.attributes['lk.log.source'], l.body)),
      [(failedConnectTrace, 13, 'sdk', 'could not fetch region settings (ConnectException 403)')],
    );
    final beforeOptOut = otlp.logs.where((l) => marked(l, 'before_opt_out'));
    expect(beforeOptOut, hasLength(1), reason: 'an active Room ships before the opt-out');
    expect(otlp.logs.where((l) => marked(l, 'pending')), isEmpty, reason: 'deleted, never uploaded');
    expect(otlp.logs.where((l) => marked(l, 'after_opt_out')), isEmpty, reason: 'nothing collected afterwards');
    // A trace ID scopes this run's records only if it is one: 32 hex digits, not all zero.
    final traceId = RegExp(r'^(?!0{32})[0-9a-f]{32}$');
    final trace = checkpoint.traceId;
    expect(trace, matches(traceId), reason: 'the Room has its own trace');
    // This process: its marker's trace and resource. A record of another process or run that
    // stands in for one of this run's has another trace; one of another platform, another resource.
    final processMarker = otlp.logs.singleWhere((l) => l.body == 'e2e process $marker');
    final processTrace = processMarker.traceId;
    expect(processTrace, matches(traceId), reason: 'the process has its own trace');
    expect(processTrace, isNot(trace));
    final process = otlp.logs.where((l) => l.traceId == processTrace).toList();
    final ours = {
      processTrace,
      for (final l in otlp.logs)
        if (l.attributes['e2e.marker'] == marker) l.traceId,
    };
    expect(ours, everyElement(matches(traceId)));
    expect(processMarker.resource, containsPair('service.name', 'livekit-client-flutter'));
    expect(processMarker.resource, containsPair('os.name', Platform.operatingSystem));
    for (final resource in [
      for (final l in otlp.logs)
        if (ours.contains(l.traceId)) l.resource,
      for (final s in otlp.spans)
        if (ours.contains(s.traceId)) s.resource,
    ]) {
      expect(resource, processMarker.resource, reason: 'one producer');
    }
    // Nothing of this run is recorded after the opt-out: no log, and no span that ends after it
    // (a span is exported when it ends), in any of its Rooms or the process.
    expect(
      otlp.logs.where((l) => ours.contains(l.traceId) && l.timeNanos >= optOutNanos),
      isEmpty,
      reason: 'no record after the opt-out, not even the active Room\'s disconnect',
    );
    expect(otlp.spans.where((s) => ours.contains(s.traceId) && s.endNanos >= optOutNanos), isEmpty);
    final spans = otlp.spans.where((s) => s.traceId == trace).toList();
    final logs = otlp.logs.where((l) => l.traceId == trace).toList();

    final exported = File(collectorOutput).readAsStringSync();
    for (final sentinel in [
      privateMarker,
      disposeSentinel,
      versionSentinel,
      errorSentinel,
      stringSentinel,
      urlSentinel,
      labelSentinel,
      regionBodySentinel,
      transportDetail,
      processorSentinel,
      decryptSentinel,
      cameraSentinel,
      'StreamSink is closed',
    ]) {
      expect(exported.contains(sentinel), isFalse, reason: '$sentinel stays in the app\'s log');
    }
    expect(process.where((l) => l.body == 'error during dispose'), hasLength(1));
    expect(logs.where((l) => l.body == 'v2 RPC request stream has an unexpected version; ignoring'), hasLength(1));
    expect(process.where((l) => l.body == 'an SDK warning with an error object (StateError)'), hasLength(1));
    // Fixed bodies, with the error's runtime type where there is one.
    final mine = otlp.logs.where((l) => ours.contains(l.traceId)).map((l) => l.body ?? '').toList();
    expect(mine.where((b) => b == 'Unknown DC label'), hasLength(dualPC ? 1 : 0));
    // A normal server channel the SDK ignores still has its historical local diagnostic.
    expect(
      appLog.where((r) => r.message == 'Unknown DC label: _data_track').map((r) => r.level),
      dualPC ? [Level.WARNING] : isEmpty,
    );
    expect(exported.contains('_data_track'), isFalse);
    expect(mine.where((b) => b.startsWith('could not connect (')), hasLength(1));
    expect(mine.where((b) => b.startsWith('could not prepare connection (')), hasLength(1));
    expect(mine.where((b) => b.startsWith('[WebSocketIO] did throw (')), hasLength(2), reason: 'one after the burst');
    expect(mine.where((b) => b == 'could not fetch region settings (ConnectException 403)'), hasLength(1));

    // Each failure keeps its level: the app's logger gets the record at the level the SDK logged it
    // with, and the export the same severity (13 warn, 17 error), whatever text each one gets.
    void sameLevel(String exported, String appText, Level level) {
      final rows = otlp.logs.where((l) => ours.contains(l.traceId) && (l.body ?? '').startsWith(exported));
      expect(rows, isNotEmpty, reason: 'exported: $exported');
      expect(rows.map((l) => l.severity).toSet(), {level >= Level.SEVERE ? 17 : 13}, reason: exported);
      expect(
        appLog.where((r) => r.message.contains(appText)).map((r) => r.level).toSet(),
        {level},
        reason: 'app log: $appText',
      );
    }

    for (final (summary, appText) in [
      ('setRemoteDescription() failed', 'setRemoteDescription() failed with error:'),
      ('negotiate() failed', 'negotiate() failed with error:'),
      ('Unable to set munged SDP, retrying original description', 'falling back to unmodified sdp error:'),
      ('Unable to set session description', 'unable to set offer, error:'),
    ]) {
      final rows = logs.where((log) => log.body == summary);
      expect(rows.map((log) => log.severity), [13], reason: summary);
      expect(
        appLog.where((r) => r.message.contains(appText) && r.message.contains(transportDetail)).map((r) => r.level),
        [Level.WARNING],
        reason: appText,
      );
    }
    sameLevel('could not connect (', 'could not connect to ws://e2e-region.livekit.cloud/$urlSentinel', Level.WARNING);
    sameLevel('could not fetch region settings (', regionBodySentinel, Level.WARNING);
    sameLevel('could not prepare connection (', 'could not prepare connection: ', Level.WARNING);
    sameLevel('[WebSocketIO] did throw (', '[WebSocketIO] did throw ', Level.SEVERE);
    if (dualPC) sameLevel('Unknown DC label', labelSentinel, Level.WARNING);
    sameLevel('error during dispose', disposeSentinel, Level.WARNING);
    sameLevel('handleEncryptedData error (', decryptSentinel, Level.WARNING);
    // The app's log, at its default level, sees every caught native error and every packet that returned null.
    const missingManager = 'Received encrypted packet but E2EE not set up';
    expect(appLog.where((r) => r.message == missingManager), hasLength(5));
    expect(otlp.logs.where((r) => r.body == missingManager && r.traceId == processTrace), hasLength(2));
    final decryptWarnings = appLog.where((r) => r.message.startsWith('handleEncryptedData error')).toList();
    expect(decryptWarnings.map((r) => r.level), List.filled(9, Level.WARNING));
    expect(decryptWarnings.every((r) => r.message.contains(decryptSentinel)), isTrue);
    expect(
      appLog.where((r) => r.message == 'Failed to decrypt data packet').map((r) => r.level),
      List.filled(9 + 6 + 5 * (DecryptFailureLog.maxFailing + 1) + 9 * departures, Level.WARNING),
    );
    // Audio parse failures: 14 bad frames across two exported episodes.
    expect(
      appLog.where((r) => r.message.startsWith('[AudioFrameCapture] Error parsing native event')).map((r) => r.level),
      List.filled(14, Level.WARNING),
    );
    expect(
      otlp.logs
          .where((l) => (l.body ?? '').startsWith('[AudioFrameCapture]'))
          .map((l) => (l.traceId, l.severity, l.attributes['lk.log.source'], l.body)),
      List.filled(2, (processTrace, 13, 'sdk', '[AudioFrameCapture] Error parsing native event')),
    );
    // The scoped callback exports under its call even with app logging off. Ordinary mock
    // data channel callbacks run in the process scope, just like the unknown label callback.
    final decryptTrace = processTrace;
    final cryptoTrace = otlp.logs.singleWhere((l) => marked(l, 'decrypt')).traceId;
    expect(decryptTrace, isNot(cryptoTrace));
    final decryptRows = otlp.logs.where(
      (l) => l.body == 'Failed to decrypt data packet' || (l.body ?? '').startsWith('handleEncryptedData'),
    );
    expect(
      decryptRows
          .where((l) => l.traceId != decryptTrace)
          .map((l) => (l.traceId, l.severity, l.attributes['lk.log.source'], l.body)),
      [
        (cryptoTrace, 13, 'sdk', 'handleEncryptedData error (_Exception)'),
      ],
    );
    expect(
      decryptRows
          .where((l) => l.traceId == decryptTrace)
          .map((l) => (l.traceId, l.severity, l.attributes['lk.log.source'], l.body)),
      [
        (decryptTrace, 13, 'sdk', 'handleEncryptedData error (_Exception)'),
        (decryptTrace, 13, 'sdk', 'handleEncryptedData error (_Exception)'),
        (decryptTrace, 13, 'sdk', 'handleEncryptedData error (_Exception)'),
        (decryptTrace, 13, 'sdk', 'Failed to decrypt data packet'),
        (decryptTrace, 13, 'sdk', 'Failed to decrypt data packet'),
        ...List.filled(DecryptFailureLog.maxFailing, (decryptTrace, 13, 'sdk', 'Failed to decrypt data packet')),
        ...List.filled(departures + 1, (decryptTrace, 13, 'sdk', 'Failed to decrypt data packet')),
      ],
    );
    expect(
      otlp.logs
          .where((l) => (l.body ?? '').startsWith('Data packet decrypt failures from more than'))
          .map((l) => (l.traceId, l.severity, l.attributes['lk.log.source'], l.body)),
      [(decryptTrace, 13, 'sdk', 'Data packet decrypt failures from more than 64 senders and keys')],
    );
    sameLevel('Failed to re-publish a track (microphone, ', processorSentinel, Level.WARNING);
    // The failed camera switch and the dropped socket send: one warning each, with a fixed body.
    // Exact rows: owner (the process trace), severity, source and fixed body.
    Iterable<(String?, int?, Object?, String?)> rowsStarting(String prefix) => otlp.logs
        .where((l) => (l.body ?? '').startsWith(prefix))
        .map((l) => (l.traceId, l.severity, l.attributes['lk.log.source'], l.body));
    expect(rowsStarting('Failed to switch camera'), [
      (processTrace, 13, 'sdk', 'Failed to switch camera (StateError)'),
    ]);
    sameLevel('Failed to switch camera (', 'Failed to switch camera to device-$cameraSentinel', Level.WARNING);
    expect(rowsStarting('Signal socket dropped a send'), [
      (processTrace, 13, 'sdk', 'Signal socket dropped a send (StateError)'),
    ]);
    sameLevel('Signal socket dropped a send (', 'send did throw Bad state: StreamSink is closed', Level.WARNING);
    expect(appLog.where((r) => r.message.contains('send did throw')), hasLength(1), reason: 'the repeat is fine');
    sameLevel('v2 RPC request stream has an unexpected version', versionSentinel, Level.WARNING);
    sameLevel('Uncaught error returned by RPC handler', 'Uncaught error returned by RPC handler for', Level.WARNING);
    sameLevel(
      '[DataStreams] failed to dispatch opened stream',
      '[DataStreams] failed to dispatch opened stream:',
      Level.WARNING,
    );
    sameLevel('an SDK warning with an error object', 'an SDK warning with an error object', Level.WARNING);
    // A reconnect whose publisher sent no ICE restart offer: on one peer connection it negotiated
    // during the connect, so it sends one.
    if (dualPC) {
      sameLevel(
        'resumeConnection: the publisher ICE restart offer was not sent',
        'resumeConnection: the publisher',
        Level.WARNING,
      );
    }
    final spanError = otlp.logs.singleWhere(
      (l) => l.eventName == 'custom.e2e.span_error' && l.attributes['e2e.marker'] == marker,
    );
    final failed = otlp.spans.singleWhere((s) => s.traceId == spanError.traceId && s.name == 'lk.reconnect');
    expect(failed.attributes, containsPair('error.type', 'String'));
    final handlerWarning = logs.singleWhere((record) => record.body == 'Uncaught error returned by RPC handler');
    expect(handlerWarning.severity, 13);
    expect(handlerWarning.attributes, containsPair('lk.log.source', 'sdk'));
    expect(logs.where((l) => l.body == '[DataStreams] failed to dispatch opened stream'), hasLength(1));

    // Connect: one span with this platform's checkpoints; the reconnect is its own span.
    final connect = spans.singleWhere((s) => s.name == 'lk.connect');
    // Every step of the join. Two peer connections: the subscriber is primary and answers the
    // server's offer (`answer_sent`). One: the publisher negotiates during connect (`offer_sent`).
    final negotiated = dualPC ? 'answer_sent' : 'offer_sent';
    expect(
      connect.events,
      unorderedEquals([
        'signal',
        'ws_open',
        'join_recv',
        'pc_created',
        'room_connected',
        negotiated,
        'engine',
        'pc_connected',
      ]),
    );
    // In causal order: the socket opens before the join arrives; the join creates the peer
    // connections, then connects the Room; the primary negotiates on its peer connection and
    // connects after that. `signal` (connect returned) and `ws_open` (the emitter's event) both
    // follow the socket's open, in either order; `room_connected` and the negotiation both follow
    // `pc_created`, in either order.
    void before(String a, String b) => expect(
      connect.events.indexOf(a),
      lessThan(connect.events.indexOf(b)),
      reason: '$a before $b: ${connect.events}',
    );
    before('signal', 'join_recv');
    before('ws_open', 'join_recv');
    before('join_recv', 'pc_created');
    before('pc_created', 'room_connected'); // a fresh join: the Room hears of it after the peer connections exist
    before('pc_created', negotiated);
    before(negotiated, 'engine');
    before('engine', 'pc_connected');
    final stepTimes = [for (final step in connect.events) connect.eventNanos[step]!];
    expect(stepTimes, [...stepTimes]..sort(), reason: 'recorded in the order they happened');
    expect(connect.attributes, containsPair('lk.outcome', 'ok'));
    expect(connect.attributes, containsPair('lk.connect.attempt', '1'));
    final reconnect = spans.singleWhere((s) => s.name == 'lk.reconnect');
    expect(reconnect.attributes, containsPair('lk.reconnect.reason', 'signal_disconnected'));
    expect(reconnect.attributes, containsPair('lk.outcome', 'ok'));
    expect(reconnect.events, contains('attempt 1 quick'));

    final escalation = otlp.logs.singleWhere(
      (l) => l.eventName == 'custom.e2e.escalation' && l.attributes['e2e.marker'] == marker,
    );
    final full = otlp.spans.singleWhere((s) => s.traceId == escalation.traceId && s.name == 'lk.reconnect');
    // The republish failure is a warning of the reconnected Room, with a fixed body.
    expect(
      otlp.logs.where((l) => (l.body ?? '').startsWith('Failed to re-publish')).map((l) => (l.traceId, l.body)),
      [(escalation.traceId, 'Failed to re-publish a track (microphone, StateError)')],
    );
    expect(full.events, ['attempt 1 quick', 'attempt 2 full']);
    expect(full.attributes, containsPair('lk.reconnect.mode', 'full'));
    expect(full.attributes, containsPair('lk.outcome', 'ok'));

    // One span per attempted publication. Muting or unmuting opens none.
    final publishes = spans.where((s) => s.name == 'lk.publish').toList();
    expect(publishes, hasLength(5));
    expect(
      publishes.where((s) => s.attributes['lk.outcome'] == 'ok').map((s) => s.attributes['lk.track_id']),
      unorderedEquals([localAudioTrack.sid, 'TR_camera', 'TR_screen', 'TR_screen_audio']),
    );
    expect(publishes.where((s) => s.attributes['error.type'] == 'TrackPublishException'), hasLength(1));
    final subscribeSpans = spans.where((s) => s.name == 'lk.subscribe');
    expect(subscribeSpans.where((s) => s.attributes['lk.track_id'] == 'TR_attached'), hasLength(1));
    final subscribes = {for (final s in subscribeSpans) s.attributes['lk.track_id']: s};
    for (final sid in ['TR_attached', 'TR_early', remoteAudioTrack.sid]) {
      expect(subscribes[sid]?.attributes, containsPair('lk.outcome', 'ok'), reason: sid);
      expect(subscribes[sid]?.events, containsAll(['subscribed', 'first_media']), reason: sid);
    }
    expect(subscribes['TR_gone']?.attributes, containsPair('lk.outcome', 'cancelled'), reason: 'ended before media');
    final joined = subscribes['TR_early']!;
    expect(
      joined.eventNanos['subscribed']! - joined.startNanos,
      greaterThan(400 * 1000 * 1000),
      reason: 'a track published before the join is wanted from the join on, not from its arrival',
    );

    // RTC windows from one report per peer connection, each track in its direction.
    final windows = logs.where((l) => l.eventName == 'lk.rtc.stats.sample').toList();
    for (final direction in ['outbound', 'inbound']) {
      expect(
        windows.where(
          (w) => w.attributes['lk.track.kind'] == 'audio' && w.attributes['lk.track.direction'] == direction,
        ),
        isNotEmpty,
        reason: '$direction audio window',
      );
    }
    // Counters as the mock peer connections report them (4000 more bytes per read, a packet per
    // 100 bytes): a window's first reading is its baseline, every later one adds media. The mock
    // counts per peer connection: on a single one, a track subscribed later starts at the
    // connection's running count, so there the baseline is not checked.
    for (final w in windows) {
      final bytes = int.parse(w.attributes['lk.rtc.bytes']!);
      final samples = int.parse(w.attributes['lk.rtc.samples']!);
      expect(int.parse(w.attributes['lk.rtc.packets']!) * 100, bytes, reason: 'packets of ${w.attributes}');
      expect(bytes % 4000, 0, reason: 'bytes of ${w.attributes}');
      if (dualPC) expect(bytes > 0, samples > 1, reason: 'media past the baseline: ${w.attributes}');
    }
    expect(
      windows.where((w) => w.attributes['lk.track.direction'] == 'inbound' && w.attributes['lk.rtc.samples'] != '1'),
      isNotEmpty,
      reason: 'received media counted',
    );
    for (final sid in [localAudioTrack.sid, 'TR_camera', 'TR_screen', 'TR_screen_audio']) {
      expect(
        windows.where(
          (w) =>
              w.attributes['lk.track.direction'] == 'outbound' &&
              w.attributes['lk.track_id'] == sid &&
              int.parse(w.attributes['lk.rtc.bytes']!) > 0,
        ),
        isNotEmpty,
        reason: 'sent media counted for $sid',
      );
    }
    expect(windows.every((w) => w.attributes['app.call_id'] == marker), isTrue, reason: 'windows carry app attributes');

    // App data and SDK records.
    expect(checkpoint.attributes, containsPair('app.call_id', marker));
    final attributeSet = logs.singleWhere((l) => marked(l, 'attribute_set'));
    expect(attributeSet.attributes, containsPair('app.removed', marker));
    final attributeRemoved = logs.singleWhere((l) => marked(l, 'attribute_removed'));
    expect(attributeRemoved.attributes, isNot(contains('app.removed')));
    expect(attributeRemoved.attributes, containsPair('app.call_id', marker), reason: 'the others stay');
    expect(
      otlp.logs.where((l) => l.attributes['app.removed'] == marker && l.timeNanos > attributeRemoved.timeNanos),
      isEmpty,
    );
    final moved = logs.singleWhere((l) => l.eventName == 'custom.e2e.moved');
    expect(moved.attributes, containsPair('lk.pii.room_name', 'moved_room'));
    expect(moved.attributes, containsPair('lk.room_id', 'RM_moved'));
    final warning = logs.singleWhere((l) => l.body == 'Participant not found for sid $marker');
    expect(warning.spanId, isEmpty, reason: 'no span open: filed under the Room\'s session');
    // Identity is captured with the record, before the move.
    expect(warning.attributes, containsPair('lk.pii.room_name', 'room_name'));
    expect(
      otlp.logs.where((l) => l.eventName.isEmpty).every((l) => l.severity >= 13),
      isTrue,
      reason: 'log records are warnings and errors only',
    );

    // The session ends once, never on the reconnect.
    final ended = logs.singleWhere((l) => l.eventName == 'lk.room.disconnected');
    expect(ended.attributes, containsPair('lk.disconnect_reason', 'CLIENT_INITIATED'));

    expect(
      process
          .where((l) => l.eventName == 'lk.device.audio_route.changed')
          .map((l) => l.attributes['lk.device.audio_route.outputs']),
      ['wired_headset'],
    );
    expect(
      otlp.logs
          .where((l) => l.traceId == failedConnectTrace && l.eventName == 'lk.room.disconnected')
          .map((l) => l.attributes['lk.disconnect_reason']),
      ['JOIN_FAILURE'],
    );
    expect(
      otlp.logs
          .where((l) => l.traceId == spanError.traceId && l.eventName == 'lk.room.disconnected')
          .map((l) => l.attributes['lk.disconnect_reason']),
      ['CLIENT_INITIATED'],
    );

    // Device: the state's initial values and what this platform can post.
    for (final event in ['lk.device.memory.changed', 'lk.device.network.changed', 'lk.device.app_state.changed']) {
      expect(process.where((l) => l.eventName == event), isNotEmpty, reason: event);
    }
    for (final event in ['lk.device.thermal.changed', 'lk.device.low_power.changed']) {
      expect(process.where((l) => l.eventName == event), isEmpty, reason: '$event: no source, reported unknown');
    }
    expect(process.where((l) => l.attributes['lk.device.app_state'] == 'background'), isNotEmpty);
    expect(process.where((l) => l.attributes['lk.device.memory.pressure'] == 'warning'), isNotEmpty);
    expect(
      process.where(
        (l) => l.eventName == 'lk.device.capture.failed' && l.attributes['lk.device.capture.device'] == 'microphone',
      ),
      isNotEmpty,
    );
  });

  group('transport', () {
    late HttpServer collector;
    final client = http.Client();

    setUp(() async => collector = await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    tearDown(() => collector.close(force: true));

    ffi.ExportRequest requestTo(int port) => ffi.ExportRequest(
      url: 'http://127.0.0.1:$port/v1/logs',
      headers: {'Authorization': 'Bearer token'},
      body: Uint8List.fromList([1, 2, 3]),
    );

    test('passes the collector\'s answer through untouched', () async {
      collector.listen((request) async {
        final body = await request.fold<List<int>>([], (all, chunk) => all..addAll(chunk));
        request.response
          ..statusCode = body.length == 3 && request.headers.value('authorization') == 'Bearer token' ? 429 : 400
          ..headers.set('Retry-After', '7')
          ..write('quota');
        await request.response.close();
      });
      final response = await sendExport(client, requestTo(collector.port));
      expect(response.status, 429);
      expect(response.headers['retry-after'], '7');
      expect(utf8.decode(response.body), 'quota');
    });

    test('never follows a redirect with the token', () async {
      final elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => elsewhere.close(force: true));
      var followed = false;
      elsewhere.listen((request) {
        followed = true;
        unawaited(request.response.close());
      });
      collector.listen((request) async {
        request.response
          ..statusCode = 307
          ..headers.set('Location', 'http://127.0.0.1:${elsewhere.port}/v1/logs');
        await request.response.close();
      });
      final response = await sendExport(client, requestTo(collector.port));
      expect(response.status, 307, reason: 'the redirect is the answer');
      expect(followed, isFalse);
    });

    test('a collector that never answers cannot hold the queue', () async {
      final unanswered = <HttpRequest>[];
      collector.listen(unanswered.add); // accepts, never replies
      exportTimeout = const Duration(milliseconds: 300);
      addTearDown(() => exportTimeout = const Duration(seconds: 10));
      await expectLater(
        sendExport(client, requestTo(collector.port)).timeout(const Duration(seconds: 5)),
        throwsA(isA<http.RequestAbortedException>()),
      );
      expect(unanswered, hasLength(1));
    });

    test('no answer is its only error', () async {
      final port = collector.port;
      await collector.close(force: true);
      await expectLater(sendExport(client, requestTo(port)), throwsA(isA<http.ClientException>()));
    });
  });
}

Future<bool> _reachable(Uri endpoint) async {
  try {
    final socket = await Socket.connect(endpoint.host, endpoint.port, timeout: const Duration(seconds: 1));
    socket.destroy();
    return true;
  } catch (_) {
    return false;
  }
}

/// Ships everything the core holds.
Future<void> _flush() async {
  for (var i = 0; i < 10; i++) {
    await ffi.telemetryFlush(); // drains the whole cache the network allows
    if ((ffi.telemetryStats()?.cachedBatches ?? 0) == 0) break;
  }
}

/// What the collector wrote: OTLP/JSON, one export request per line; only the records stamped at
/// or after `since` (unix nanoseconds). Only complete lines: the collector can be writing one for
/// another test process right now.
class OtlpFile {
  final logs = <OtlpLog>[];
  final spans = <OtlpSpan>[];

  OtlpFile(String path, {required int since}) {
    final text = File(path).readAsStringSync();
    for (final line in text.substring(0, text.lastIndexOf('\n') + 1).split('\n')) {
      if (!line.startsWith('{')) continue;
      final request = jsonDecode(line) as Map<String, dynamic>;
      for (final (resource, scope) in _children(request, 'resourceLogs', 'scopeLogs')) {
        for (final record in scope['logRecords'] as List? ?? []) {
          if (_nanos(record['timeUnixNano']) < since) continue;
          logs.add(
            OtlpLog(
              eventName: record['eventName'] as String? ?? '',
              body: (record['body'] as Map?)?['stringValue'] as String?,
              traceId: record['traceId'] as String? ?? '',
              spanId: record['spanId'] as String? ?? '',
              severity: record['severityNumber'] as int? ?? 0,
              timeNanos: _nanos(record['timeUnixNano']),
              attributes: _attributes(record['attributes']),
              resource: resource,
            ),
          );
        }
      }
      for (final (resource, scope) in _children(request, 'resourceSpans', 'scopeSpans')) {
        for (final span in scope['spans'] as List? ?? []) {
          if (_nanos(span['startTimeUnixNano']) < since) continue;
          final events = span['events'] as List? ?? [];
          spans.add(
            OtlpSpan(
              name: span['name'] as String? ?? '',
              traceId: span['traceId'] as String? ?? '',
              startNanos: _nanos(span['startTimeUnixNano']),
              endNanos: _nanos(span['endTimeUnixNano']),
              attributes: _attributes(span['attributes']),
              resource: resource,
              events: [for (final event in events) event['name'] as String],
              eventNanos: {for (final event in events) event['name'] as String: _nanos(event['timeUnixNano'])},
            ),
          );
        }
      }
    }
  }

  /// Each scope with its resource's attributes.
  static Iterable<(Map<String, String>, Map<String, dynamic>)> _children(
    Map<String, dynamic> request,
    String resources,
    String scopes,
  ) => [
    for (final resource in request[resources] as List? ?? [])
      for (final scope in resource[scopes] as List? ?? [])
        (_attributes((resource['resource'] as Map?)?['attributes']), scope as Map<String, dynamic>),
  ];

  /// OTLP/JSON writes uint64 as a decimal string.
  static int _nanos(Object? value) => value is int ? value : int.tryParse('$value') ?? 0;

  /// OTLP/JSON attributes (`[{key, value: {stringValue | intValue | boolValue | doubleValue}}]`) as strings.
  static Map<String, String> _attributes(Object? value) => {
    for (final pair in value as List? ?? [])
      if ((pair['value'] as Map).isNotEmpty) pair['key'] as String: '${(pair['value'] as Map).values.first}',
  };
}

class OtlpLog {
  final String eventName;
  final String? body;
  final String traceId;
  final String spanId;
  final int severity;
  final int timeNanos;
  final Map<String, String> attributes;
  final Map<String, String> resource;
  OtlpLog({
    required this.eventName,
    required this.body,
    required this.traceId,
    required this.spanId,
    required this.severity,
    required this.timeNanos,
    required this.attributes,
    required this.resource,
  });
}

class OtlpSpan {
  final String name;
  final String traceId;
  final int startNanos;
  final int endNanos;
  final Map<String, String> attributes;
  final Map<String, String> resource;

  /// Span event names: the checkpoints (`ws_open`, `first_media`, `attempt 1 quick`, …).
  final List<String> events;
  final Map<String, int> eventNanos;
  OtlpSpan({
    required this.name,
    required this.traceId,
    required this.startNanos,
    required this.endNanos,
    required this.attributes,
    required this.resource,
    required this.events,
    required this.eventNanos,
  });
}

class _Disposable extends Disposable {}

/// A platform peer that includes local diagnostic text in its description errors.
class _RejectedDescription extends MockPeerConnection {
  _RejectedDescription(this.detail);
  final String detail;

  @override
  Future<void> setRemoteDescription(rtc.RTCSessionDescription description) async => throw StateError(detail);

  @override
  Future<void> setLocalDescription(rtc.RTCSessionDescription description) async => throw StateError(detail);
}

/// A camera track whose restart fails with [error], like a platform that cannot open a device.
class _FailingCamera extends LocalVideoTrack {
  _FailingCamera(this.error)
    : super(
        TrackSource.camera,
        FakeMediaStream('switch'),
        FakeMediaStreamTrack(id: 'switch', kind: 'video'),
        const CameraCaptureOptions(),
      );

  final Object error;

  @override
  Future<void> restartTrack([LocalTrackOptions? options]) => Future.error(error);
}

/// An app's audio processor whose [onPublish] throws an error with app text.
class _ThrowingProcessor implements TrackProcessor<AudioProcessorOptions> {
  _ThrowingProcessor(this.text);
  final String text;

  @override
  String get name => 'throwing';
  @override
  Future<void> init(AudioProcessorOptions options) async {}
  @override
  Future<void> restart(AudioProcessorOptions options) async {}
  @override
  Future<void> destroy() async {}
  @override
  Future<void> onPublish(Room room) async => throw StateError(text);
  @override
  Future<void> onUnpublish() async {}
  @override
  rtc.MediaStreamTrack? get processedTrack => null;
}

/// Returns null for every packet while [failing], like an implementation that reports no error.
class NullingE2EEManager extends TestE2EEManager {
  bool failing = true;
  @override
  Future<Uint8List?> handleEncryptedData({
    required Uint8List data,
    required Uint8List iv,
    required String participantIdentity,
    required int keyIndex,
  }) async =>
      failing ? null : lk_models.EncryptedPacketPayload(user: lk_models.UserPacket(payload: [1])).writeToBuffer();
}

/// Waits for [gate], then returns null, like a failed decrypt, or throws [error] for `thrower`.
class _GatedManager extends TestE2EEManager {
  final error = StateError('custom manager');
  var gate = Completer<void>();

  @override
  Future<Uint8List?> handleEncryptedData({
    required Uint8List data,
    required Uint8List iv,
    required String participantIdentity,
    required int keyIndex,
  }) async {
    await gate.future;
    if (participantIdentity == 'thrower') throw error;
    return null;
  }
}
