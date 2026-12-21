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

/// What a Room's session hands the core, against a spy session: stats polling under track churn
/// and a stuck peer connection, room updates, and SDK warnings whatever the console level.
@TestOn('vm')
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/ffi/ffi_io.dart' as ffi;
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/http_client.dart';
import 'package:livekit_client/src/support/websocket.dart';
import 'package:livekit_client/src/telemetry/telemetry_io.dart' show telemetryDisconnectReason, telemetryScopeFactory;
import '../core/preconnect_failover_test.dart' show cloudUri, providerWith, token;
import '../mock/e2e_container.dart';
import '../mock/media_stream_mock.dart';
import '../mock/peerconnection_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _SpyScope spy;
  late E2EContainer container;

  setUp(() async {
    spy = _SpyScope();
    final real = telemetryScopeFactory;
    addTearDown(() => telemetryScopeFactory = real);
    telemetryScopeFactory = () {
      final scope = real();
      if (scope == null) return null;
      scope.dispose();
      return spy;
    };
    resetMockDataChannels();
    container = E2EContainer();
    addTearDown(() {
      MockPeerConnection.onGetStats = null;
      return container.dispose();
    });
    expect(container.room.telemetry, isNotNull, reason: 'the host regression suite requires native Room telemetry');
    await container.connectRoom(
      otherParticipants: [
        lk_models.ParticipantInfo(
          sid: 'PA_other',
          identity: 'other',
          state: lk_models.ParticipantInfo_State.ACTIVE,
          tracks: [lk_models.TrackInfo(sid: 'TR_other', type: lk_models.TrackType.AUDIO)],
        ),
      ],
    );
  });

  for (final reuseSid in [false, true]) {
    test('full rejoin retires the old pending subscription (reuse SID: $reuseSid)', () async {
      final room = container.room;
      final pub = room.remoteParticipants.values.single.trackPublications.values.single;
      expect(pub.track, isNull);
      expect(spy.trackCalls, ['start:${pub.sid}']);
      final ws = container.wsConnector;
      Future<void> waitForSocket(Object? previous) async {
        for (var i = 0; i < 500 && identical(previous, ws.handlers); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(identical(previous, ws.handlers), isFalse);
      }

      final original = ws.handlers;
      ws.onDispose();
      await waitForSocket(original);
      expect(isResumeUri(ws.uri!), isTrue);
      final resume = ws.handlers;
      ws.onData(
        lk_rtc.SignalResponse(leave: lk_rtc.LeaveRequest(action: lk_rtc.LeaveRequest_Action.RECONNECT)).writeToBuffer(),
      );
      await waitForSocket(resume);
      expect(isResumeUri(ws.uri!), isFalse);
      final rejoined = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
      await container.answerJoin(
        otherParticipants: [
          if (reuseSid)
            lk_models.ParticipantInfo(
              sid: 'PA_replacement',
              identity: 'replacement',
              state: lk_models.ParticipantInfo_State.ACTIVE,
              tracks: [lk_models.TrackInfo(sid: pub.sid, type: lk_models.TrackType.AUDIO)],
            ),
        ],
      );
      await rejoined;
      expect(room.remoteParticipants.values.expand((p) => p.trackPublications.keys).contains(pub.sid), reuseSid);
      expect(spy.trackCalls, ['start:${pub.sid}', 'end:${pub.sid}', if (reuseSid) 'start:${pub.sid}']);
    });
  }

  /// Track signals (a subscribe intent) every 100 ms for [duration].
  Future<void> churn(Duration duration) async {
    final publication = container.room.remoteParticipants.values.first.trackPublications.values.first;
    for (final end = DateTime.now().add(duration); DateTime.now().isBefore(end);) {
      container.room.telemetry?.subscribeStarted(publication);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  for (final (retrySucceeds, hangUp) in [(true, true), (true, false), (false, false)]) {
    test('only the final disconnect is reported when regional retry succeeds=$retrySucceeds, hangUp=$hangUp', () async {
      final room = container.room;
      await room.disconnect();
      final next = _SpyScope();
      telemetryScopeFactory = () => next;
      sdkHttpClientFactoryForTesting = (_) => MockClient((_) async => http.Response('region unavailable', 403));
      addTearDown(() => sdkHttpClientFactoryForTesting = null);
      room.regionUrlProviderForTesting = providerWith(['other']);
      container.wsConnector
        ..connectError = WebSocketException('unavailable')
        ..connectErrorOnce = retrySucceeds;
      final opened = retrySucceeds
          ? container.client.events.waitFor<SignalConnectedEvent>(duration: const Duration(seconds: 5))
          : null;
      final connecting = room.connect(cloudUri, token, connectOptions: testConnectOptions());
      if (opened != null) {
        await opened;
        expect(next.terminals, isEmpty);
        await container.answerJoin();
        await connecting;
        expect(container.wsConnector.uri?.host, 'other.livekit.cloud');
        expect(next.terminals, isEmpty);
        if (hangUp) await room.disconnect();
      } else {
        await expectLater(connecting, throwsA(isA<ConnectException>()));
      }
      await room.dispose();
      expect(next.terminals, [retrySucceeds ? ffi.DisconnectReason.clientInitiated : ffi.DisconnectReason.joinFailure]);
      expect(next.calls.indexOf('terminal'), lessThan(next.calls.indexOf('dispose')));
    });
  }

  test('the final regional dial supplies its specific SDK terminal reason', () async {
    final room = container.room;
    await room.disconnect();
    final next = _SpyScope();
    telemetryScopeFactory = () => next;
    final attempts = <DisconnectReason?>[];
    final cancel = container.engine.events.on<EngineDisconnectedEvent>((event) {
      if (event.failedConnectAttempt) attempts.add(event.reason);
    });
    addTearDown(cancel);
    // The core represents both SDK reasons as JOIN_FAILURE. Observe the input to that conversion too.
    final sdkTerminals = <DisconnectReason?>[];
    final convert = telemetryDisconnectReason;
    addTearDown(() => telemetryDisconnectReason = convert);
    telemetryDisconnectReason = (reason) {
      sdkTerminals.add(reason);
      return convert(reason);
    };

    final error = CertificatePinningException('mock signal failure', host: 'other.livekit.cloud');
    room.regionUrlProviderForTesting = providerWith(['other']);
    container.wsConnector.connectError = WebSocketException('first region unavailable');
    sdkHttpClientFactoryForTesting = (_) => MockClient((request) async {
      if (request.url.path.endsWith('/validate')) container.wsConnector.connectError = error;
      return http.Response('region unavailable', 403);
    });
    addTearDown(() => sdkHttpClientFactoryForTesting = null);
    await expectLater(room.connect(cloudUri, token, connectOptions: testConnectOptions()), throwsA(same(error)));
    expect(container.wsConnector.uri?.host, 'other.livekit.cloud');
    await room.dispose();
    expect(attempts, [DisconnectReason.joinFailure, DisconnectReason.signalingConnectionFailure]);
    expect(sdkTerminals, [attempts.last]);
    expect(next.terminals, [ffi.DisconnectReason.joinFailure]);
  });

  for (final hangUp in [false, true]) {
    test('a connected room reports one terminal before releasing its scope (disconnect first=$hangUp)', () async {
      if (hangUp) await container.room.disconnect();
      await container.dispose();
      expect(spy.terminals, [ffi.DisconnectReason.clientInitiated]);
      expect(spy.calls.indexOf('terminal'), lessThan(spy.calls.indexOf('dispose')));
    });
  }

  test('the server reason survives disposal after an established call ends', () async {
    final left = container.room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 3));
    container.wsConnector.onData(
      lk_rtc.SignalResponse(
        leave: lk_rtc.LeaveRequest(
          reason: lk_models.DisconnectReason.ROOM_DELETED,
          action: lk_rtc.LeaveRequest_Action.DISCONNECT,
        ),
      ).writeToBuffer(),
    );
    await left;
    await container.dispose();
    expect(spy.terminals, [ffi.DisconnectReason.roomDeleted]);
  });

  test('a stats read in flight cannot restore unpublished local or unsubscribed remote tracks', () async {
    final remote = container.room.remoteParticipants.values.single;
    final local = container.room.localParticipant!;
    final subscribed = container.room.events.waitFor<TrackSubscribedEvent>(duration: const Duration(seconds: 3));
    container.engine.events.emit(
      EngineTrackAddedEvent(
        track: FakeMediaStreamTrack(id: 'TR_other', kind: 'audio'),
        stream: FakeMediaStream('PA_other|stream'),
        receiver: null,
      ),
    );
    await subscribed;
    local.addTrackPublication(
      LocalTrackPublication<LocalAudioTrack>(
        participant: local,
        info: lk_models.TrackInfo(sid: 'TR_local', type: lk_models.TrackType.AUDIO),
        track: LocalAudioTrack(
          TrackSource.microphone,
          FakeMediaStream('stream'),
          FakeMediaStreamTrack(id: 'mic', kind: 'audio'),
          const AudioCaptureOptions(),
        ),
      ),
    );
    final held = Completer<void>(), release = Completer<void>();
    // Let one report through first so both mappings are known to be observable.
    await spy.nextReport.future.timeout(const Duration(seconds: 3));
    expect(spy.maps.last, {'mic': 'TR_local', 'TR_other': 'TR_other'});
    MockPeerConnection.onGetStats = () {
      held.complete();
      MockPeerConnection.onGetStats = null;
      return release.future;
    };
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    await held.future.timeout(const Duration(seconds: 3));
    await remote.trackPublications['TR_other']!.unsubscribe();
    await local.removePublishedTrack('TR_local');
    await Future<void>.delayed(Duration.zero);
    expect(spy.endedTracks, containsAll(['TR_local', 'TR_other']));
    // A resubscription can reuse the WebRTC ID and the existing publication.
    final resubscribed = container.room.events.waitFor<TrackSubscribedEvent>(duration: const Duration(seconds: 3));
    container.engine.events.emit(
      EngineTrackAddedEvent(
        track: FakeMediaStreamTrack(id: 'TR_other', kind: 'audio'),
        stream: FakeMediaStream('PA_other|replacement'),
        receiver: null,
      ),
    );
    await resubscribed;
    final before = spy.maps.length;
    final submitted = spy.nextReport.future;
    release.complete();
    await submitted.timeout(const Duration(seconds: 3));
    expect(spy.maps.skip(before), everyElement(isEmpty));
  });

  test('a routing failure on the first connection recovers on the next connection', () async {
    final failed = _SpyScope()..failRoute = true;
    telemetryScopeFactory = () => failed;
    final other = E2EContainer();
    addTearDown(other.dispose);
    await other.connectRoom();
    expect(failed.calls, ['start', 'route', 'dispose']);
    await other.room.disconnect();
    final healthy = _SpyScope();
    telemetryScopeFactory = () => healthy;
    await other.connectRoom();
    expect(healthy.calls.take(2), ['route', 'start']);
    expect(healthy.room?.participantIdentity, isNotEmpty);
    other.wsConnector.onData(lk_rtc.SignalResponse(refreshToken: 'healthy-refresh').writeToBuffer());
    await Future<void>.delayed(Duration.zero);
    expect(healthy.tokens.last, 'healthy-refresh');
  });

  test('track signals every 100 ms never postpone a 1 s poll', () async {
    final before = spy.submissions;
    await churn(const Duration(seconds: 4));
    expect(spy.submissions - before, greaterThanOrEqualTo(4), reason: 'one poll per second, two peer connections');
  });

  test('one read at a time, whatever signals arrive meanwhile', () async {
    var inFlight = 0, most = 0;
    MockPeerConnection.onGetStats = () async {
      most = ++inFlight > most ? inFlight : most;
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      inFlight--;
    };
    await churn(const Duration(seconds: 4));
    expect(most, 1);
  });

  test('a peer connection that never answers holds no poll', () async {
    MockPeerConnection.onGetStats = () {
      MockPeerConnection.onGetStats = null;
      return Completer<void>().future; // never answers
    };
    await Future<void>.delayed(const Duration(seconds: 2));
    final stuck = spy.submissions;
    await Future<void>.delayed(const Duration(seconds: 6)); // past the 5 s bound
    expect(spy.submissions, greaterThan(stuck), reason: 'the next reads go on');
  });

  test('a read in flight at a terminal disconnect hands nothing over and reads nothing more', () async {
    final held = Completer<void>(), release = Completer<void>();
    MockPeerConnection.onGetStats = () async {
      if (held.isCompleted) return;
      held.complete();
      await release.future;
    };
    await held.future.timeout(const Duration(seconds: 3));
    await container.room.disconnect();
    final reads = MockPeerConnection.statsCalls, submissions = spy.submissions;
    release.complete();
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(container.room.connectionState, ConnectionState.disconnected);
    expect(MockPeerConnection.statsCalls, reads, reason: 'no other peer connection read');
    expect(spy.submissions, submissions, reason: 'the held report is dropped');
  });

  test('a quiet resume rearms a poll that expired during the socket handshake', () async {
    final ws = container.wsConnector;
    final gate = Completer<void>();
    final previous = ws.handlers;
    ws.connectGate = gate.future;
    ws.onDispose();
    while (ws.uri == null || !isResumeUri(ws.uri!)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(container.room.connectionState, ConnectionState.disconnected);
    final before = spy.submissions;
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(spy.submissions, before);
    gate.complete();
    while (identical(ws.handlers, previous)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final resumed = container.room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await resumed;
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(spy.submissions, greaterThan(before));
    await container.dispose();
    final stopped = spy.submissions;
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(spy.submissions, stopped);
  });

  test('a fresh connection starts with an empty identity before routing and opening its span', () async {
    expect(spy.room?.participantIdentity, isNotEmpty);
    final previous = spy;
    final reading = Completer<void>();
    final finish = Completer<void>();
    MockPeerConnection.onGetStats = () {
      MockPeerConnection.onGetStats = null;
      reading.complete();
      return finish.future;
    };
    addTearDown(() {
      if (!finish.isCompleted) finish.complete();
    });
    await reading.future.timeout(const Duration(seconds: 5));
    spy = _SpyScope();
    container.room.setTelemetryAttribute('app.call', 'sentinel');
    container.room.setTelemetryAttribute('app.removed', 'removed');
    container.room.setTelemetryAttribute('app.removed', null);
    previous.calls.clear();
    // Already submitted by the old socket, still queued on the asynchronous broadcast streams.
    container.client.events.emit(SignalTokenUpdatedEvent(token: 'old-refresh'));
    container.client.events.emit(SignalRoomUpdateEvent(room: lk_models.Room(sid: 'old-room')));
    await expectLater(
      container.room.telemetry!.connect('wss://next.invalid', 'synthetic', () async => throw StateError('no join')),
      throwsStateError,
    );
    finish.complete();
    await Future<void>.delayed(Duration.zero);
    expect(previous.calls, ['dispose']);
    expect(spy.submissions, 0, reason: 'an old peer report cannot enter the new call');
    expect(spy.tokens, ['synthetic']);
    expect(spy.room, isNull);
    expect(spy.attributes, {'app.call': 'sentinel'});
    expect(spy.connectionIdentities, [
      <String?>[null, null, null, null],
      <String?>[null, null, null, null],
    ]);
    container.wsConnector.onData(
      lk_rtc.SignalResponse(
        roomUpdate: lk_rtc.RoomUpdate(room: lk_models.Room(name: 'next')),
      ).writeToBuffer(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(
      [spy.room?.name, spy.room?.sid, spy.room?.participantSid, spy.room?.participantIdentity],
      ['next', null, null, null],
    );
  });

  for (final failure in ['scope replacement', 'route']) {
    test('a failed $failure isolates later events without failing the new join', () async {
      final room = container.room;
      final oldUrl = spy.url!;
      final next = _SpyScope();
      telemetryScopeFactory = () => failure == 'scope replacement' ? throw StateError('no clean scope') : next;
      final target = failure == 'scope replacement' ? oldUrl : 'wss://second.invalid';
      // A cannot be cleared. Neither failure may fall back to it, even on the same host.
      spy.failClear = failure == 'scope replacement';
      spy.failRoute = failure == 'route';
      next.failRoute = failure == 'route';
      room.setTelemetryAttribute('app.call', 'sentinel');
      await room.disconnect();
      spy.calls.clear();
      final joining = room.connect(target, 'synthetic');
      await container.answerJoin();
      await joining;
      expect(room.connectionState, ConnectionState.connected);
      room.emitTelemetryEvent('later');
      room.setTelemetryAttribute('app.later', 'sentinel');
      container.wsConnector.onData(lk_rtc.SignalResponse(refreshToken: 'synthetic-refresh').writeToBuffer());
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          roomUpdate: lk_rtc.RoomUpdate(room: lk_models.Room(name: 'later')),
        ).writeToBuffer(),
      );
      container.wsConnector.onData(
        lk_rtc.SignalResponse(
          streamStateUpdate: lk_rtc.StreamStateUpdate(
            streamStates: [lk_rtc.StreamStateInfo(participantSid: 'missing', trackSid: 'missing')],
          ),
        ).writeToBuffer(),
      );
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      final recovered = _SpyScope();
      telemetryScopeFactory = () => recovered;
      await room.disconnect();
      await container.connectRoom();
      expect(recovered.calls.take(3), ['route', 'setAttribute', 'start']);
      expect(recovered.room?.participantIdentity, isNotEmpty);
      expect(recovered.attributes, {'app.call': 'sentinel'});
      await container.dispose();
      expect(spy.calls, ['dispose']);
      expect(next.calls, failure == 'route' ? ['route', 'dispose'] : isEmpty);
    });
  }

  test('a room update refreshes the identity', () async {
    container.wsConnector.onData(
      lk_rtc.SignalResponse(
        roomUpdate: lk_rtc.RoomUpdate(room: lk_models.Room(name: 'renamed_room')),
      ).writeToBuffer(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(spy.room?.name, 'renamed_room');
    expect(spy.room?.sid, isNotNull, reason: 'an update without a sid keeps the one from the join');
    expect(spy.room?.participantIdentity, isNotNull);
    final url = spy.url;
    container.wsConnector.onData(lk_rtc.SignalResponse(refreshToken: 'current-refresh').writeToBuffer());
    await Future<void>.delayed(Duration.zero);
    expect(spy.tokens.last, 'current-refresh');
    expect(spy.url, url);
    expect(spy.room?.name, 'renamed_room');
  });

  test('SDK warnings reach telemetry whatever the console level', () async {
    hierarchicalLoggingEnabled = true;
    final level = logger.level;
    addTearDown(() => logger.level = level);
    disableLogging();
    final console = <LogRecord>[];
    final listening = logger.onRecord.listen(console.add);
    addTearDown(listening.cancel);
    // A warning from one of the Room's handlers: filed under its session.
    container.wsConnector.onData(
      lk_rtc.SignalResponse(
        streamStateUpdate: lk_rtc.StreamStateUpdate(
          streamStates: [lk_rtc.StreamStateInfo(participantSid: 'nobody', trackSid: 'TR_nobody')],
        ),
      ).writeToBuffer(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(spy.logs.map((r) => r.body), contains('Participant not found for sid nobody'));
    expect(console, isEmpty, reason: 'the console stays silent');
  });
}

/// Records what the session hands the core and asks for a poll every second; everything else is
/// accepted and ignored (a span it cannot start is skipped).
class _SpyScope implements ffi.TelemetryScope {
  final trackCalls = <String>[];
  @override
  void subscribeStarted({required ffi.SpanTrack track}) => trackCalls.add('start:${track.sid}');
  var submissions = 0;
  final terminals = <ffi.DisconnectReason>[];
  final endedTracks = <String>[];
  final maps = <Map<String, String>>[];
  var nextReport = Completer<void>();

  @override
  void disconnected({required ffi.DisconnectReason reason}) {
    terminals.add(reason);
    calls.add('terminal');
  }

  @override
  void trackEnded({required String sid}) {
    endedTracks.add(sid);
    trackCalls.add('end:$sid');
  }

  bool failClear = false, failRoute = false;
  String? url;
  final tokens = <String>[];
  final calls = <String>[];
  final attributes = <String, String>{};

  @override
  void setAttribute({required String key, required String? value}) {
    calls.add('setAttribute');
    if (value == null) {
      attributes.remove(key);
    } else {
      attributes[key] = value;
    }
  }

  ffi.RoomIdentity? room;
  final connectionIdentities = <List<String?>>[];
  void recordIdentity() =>
      connectionIdentities.add([room?.sid, room?.name, room?.participantSid, room?.participantIdentity]);

  @override
  void setServer({required String url, required String token}) {
    calls.add('route');
    if (failRoute) throw StateError('route');
    this.url = url;
    tokens.add(token);
    recordIdentity();
  }

  @override
  ffi.TelemetrySpan start({required ffi.SpanName name, required ffi.TelemetrySpan? parent}) {
    calls.add('start');
    if (name is ffi.ConnectSpanName) recordIdentity();
    throw UnsupportedError('spy has no span');
  }

  final logs = <ffi.LogRecord>[];

  @override
  int statsPollIntervalMs() {
    calls.add('poll');
    return 1000;
  }

  @override
  void recordPeerStats({
    required List<ffi.RtcStat> report,
    required Map<String, String> tracks,
    required int? timestampNs,
  }) {
    calls.add('stats');
    submissions++;
    maps.add(tracks);
    nextReport.complete();
    nextReport = Completer<void>();
  }

  @override
  void setRoom({required ffi.RoomIdentity room}) {
    final clear =
        room.sid == null && room.name == null && room.participantSid == null && room.participantIdentity == null;
    calls.add(clear ? 'clear' : 'setRoom');
    if (clear && failClear) throw StateError('clear');
    this.room = room;
  }

  @override
  void log({required ffi.LogRecord record}) {
    calls.add('log');
    logs.add(record);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls.add(invocation.memberName == #dispose ? 'dispose' : invocation.memberName.toString());
    return null;
  }
}
