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

// A publish waits for the server's answer on the signal connection it was sent on. A full
// reconnect replaces that connection, and the answer can no longer come. The publish has to fail
// at once instead of after timeouts.publish, because every other publish waits for it, the
// republish of the full reconnect too. A republish that a newer full reconnect replaced leaves
// the tracks it did not get to for the newer one.

@Timeout(Duration(seconds: 5))
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/mediastream_mock.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/test_data.dart';
import '../mock/websocket_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;
  late MockWebSocketConnector ws;

  setUp(() async {
    resetMockDataChannels();
    container = E2EContainer();
    room = container.room;
    ws = container.wsConnector;
    await container.connectRoom();
  });

  tearDown(() async {
    await container.dispose();
  });

  Future<void> awaitNewSocket(Object? previousHandlers) async {
    for (var i = 0; i < 200 && identical(ws.handlers, previousHandlers); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(identical(ws.handlers, previousHandlers), isFalse, reason: 'the SDK never opened a new signal socket');
  }

  // The AddTrackRequests sent over the current socket, oldest first.
  List<lk_rtc.AddTrackRequest> addTrackRequests() => [
    for (final data in ws.sentData)
      if (lk_rtc.SignalRequest.fromBuffer(data) case final request when request.hasAddTrack()) request.addTrack,
  ];

  Future<lk_rtc.AddTrackRequest> awaitAddTrackRequest(int index) async {
    for (var i = 0; i < 200 && addTrackRequests().length <= index; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final requests = addTrackRequests();
    expect(requests.length, greaterThan(index), reason: 'the SDK never sent AddTrackRequest #${index + 1}');
    return requests[index];
  }

  void answer(lk_rtc.AddTrackRequest request) => ws.onData(
    lk_rtc.SignalResponse(
      trackPublished: lk_rtc.TrackPublishedResponse(
        cid: request.cid,
        track: lk_models.TrackInfo(
          sid: 'TR_${request.cid}',
          type: lk_models.TrackType.AUDIO,
          source: request.source,
        ),
      ),
    ).writeToBuffer(),
  );

  // Drops the socket with a full reconnect pending, as a peer connection failure does.
  Future<void> startFullReconnect() async {
    final handlers = ws.handlers;
    container.engine.setFullReconnectOnNext(true);
    ws.onDispose();
    await awaitNewSocket(handlers);
    ws.sentData.clear();
  }

  test('a publish waiting for its answer when a full reconnect starts fails at once', () async {
    final participant = room.localParticipant!;
    final publishing = participant.publishAudioTrack(_audioTrack('mic'));
    await awaitAddTrackRequest(0);

    final failed = Stopwatch()..start();
    final result = publishing.then<Object?>((_) => null, onError: (Object error) => error);
    await startFullReconnect();
    final error = await result.timeout(const Duration(seconds: 1), onTimeout: () => 'still waiting');
    failed.stop();

    expect(error, isA<TrackPublishException>());
    expect(failed.elapsed, lessThan(const Duration(seconds: 1)));
    expect(container.engine.connectOptions.timeouts.publish, greaterThan(const Duration(seconds: 1)));
  });

  test('a full reconnect that starts during the republish of another one publishes each track once', () async {
    final participant = room.localParticipant!;
    final mic = _audioTrack('mic');
    final second = _audioTrack('second');
    for (final track in [mic, second]) {
      participant.addTrackPublication(
        LocalTrackPublication<LocalAudioTrack>(
          participant: participant,
          info: remoteAudioTrack.clone()..sid = 'TR_old_${track.mediaStreamTrack.id}',
          track: track,
        ),
      );
    }
    final reconnected = <RoomReconnectedEvent>[];
    final unpublished = <LocalTrackUnpublishedEvent>[];
    final listener = room.createListener()
      ..on<RoomReconnectedEvent>(reconnected.add)
      ..on<LocalTrackUnpublishedEvent>(unpublished.add);
    addTearDown(listener.dispose);

    // The first full reconnect joins and starts republishing. Its first AddTrackRequest is never
    // answered: the second full reconnect replaces the socket first.
    await startFullReconnect();
    await container.answerJoin();
    await awaitAddTrackRequest(0);

    final took = Stopwatch()..start();
    await startFullReconnect();
    await container.answerJoin();
    final waitReconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 2));
    answer(await awaitAddTrackRequest(0));
    answer(await awaitAddTrackRequest(1));
    await waitReconnected;
    took.stop();
    // anything the first republish could still do
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(took.elapsed, lessThan(container.engine.connectOptions.timeouts.publish));
    expect(
      addTrackRequests().map((request) => request.cid),
      [mic.getCid(), second.getCid()],
      reason: 'the second full reconnect publishes both tracks, each once',
    );
    expect(participant.trackPublications.values.map((pub) => pub.track), unorderedEquals([mic, second]));
    expect(unpublished, isEmpty, reason: 'no track was lost to the replaced republish');
    expect(reconnected, hasLength(1), reason: 'only the second full reconnect reports the reconnect');
  });

  test('a publish leaves no wait behind once answered', () async {
    final participant = room.localParticipant!;
    final publishing = participant.publishAudioTrack(_audioTrack('mic'));
    answer(await awaitAddTrackRequest(0));
    await publishing;

    expect(container.engine.signalAnswerWaitCount, 0);
  });

  test('unpublishing all tracks during a republish stops the tracks it has not published again', () async {
    final participant = room.localParticipant!;
    final mic = _audioTrack('mic') as _StartedAudioTrack;
    final second = _audioTrack('second') as _StartedAudioTrack;
    for (final track in [mic, second]) {
      participant.addTrackPublication(
        LocalTrackPublication<LocalAudioTrack>(
          participant: participant,
          info: remoteAudioTrack.clone()..sid = 'TR_old_${track.mediaStreamTrack.id}',
          track: track,
        ),
      );
    }
    final unpublished = <String>[];
    final listener = room.createListener()..on<LocalTrackUnpublishedEvent>((e) => unpublished.add(e.publication.sid));
    addTearDown(listener.dispose);

    // The republish waits for the server's answer to the first track, the second one waits its turn.
    await startFullReconnect();
    await container.answerJoin();
    final request = await awaitAddTrackRequest(0);

    await participant.unpublishAllTracks();
    expect(second.stops, greaterThan(0), reason: 'the track waiting its turn kept capturing');
    expect(mic.stops, greaterThan(0));
    expect(unpublished, unorderedEquals(['TR_old_mic', 'TR_old_second']));

    // The answer to the first track still comes: the republish unpublishes it again.
    answer(request);
    for (var i = 0; i < 100 && participant.trackPublications.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(participant.trackPublications, isEmpty);
    expect(unpublished, hasLength(3), reason: 'the late republish is unpublished and reported too');
    expect(addTrackRequests().map((r) => r.cid), [mic.getCid()], reason: 'the second track was not published again');
  });

  test('a republish that a newer full reconnect replaced while it waited does not publish on the newer one', () async {
    final participant = room.localParticipant!;
    final gate = Completer<void>();
    final mic = _GatedAudioTrack('mic', gate.future);
    participant.addTrackPublication(
      LocalTrackPublication<LocalAudioTrack>(
        participant: participant,
        info: remoteAudioTrack.clone()..sid = 'TR_old_mic',
        track: mic,
      ),
    );

    // The first full reconnect's republish starts the track and waits there, before it sends anything.
    await startFullReconnect();
    await container.answerJoin();
    for (var i = 0; i < 100 && mic.starts == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(mic.starts, 1);

    // A second full reconnect replaces the connection and opens its socket meanwhile.
    await startFullReconnect();
    await container.answerJoin();
    final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 2));
    gate.complete();

    // Only the second full reconnect's republish sends the track, on its own connection.
    answer(await awaitAddTrackRequest(0));
    await reconnected;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(addTrackRequests().map((r) => r.cid), [mic.getCid()]);
    expect(participant.trackPublications.values.map((pub) => pub.track), [mic]);
    // handed to the second republish, not stopped: a stop would destroy a processor kept while muted
    expect(mic.stops, 0);
  });

  test('a track that fails to stop does not keep the others capturing', () async {
    final participant = room.localParticipant!;
    final failing = _StopFailingAudioTrack('failing');
    final second = _audioTrack('second') as _StartedAudioTrack;
    for (final track in [failing, second]) {
      participant.addTrackPublication(
        LocalTrackPublication<LocalAudioTrack>(
          participant: participant,
          info: remoteAudioTrack.clone()..sid = 'TR_old_${track.mediaStreamTrack.id}',
          track: track,
        ),
      );
    }

    // Both wait in the republish, the first for its answer.
    await startFullReconnect();
    await container.answerJoin();
    await awaitAddTrackRequest(0);

    final disconnected = room.events.waitFor<RoomDisconnectedEvent>(duration: const Duration(seconds: 2));
    await room.disconnect();
    await disconnected;

    expect(failing.stops, greaterThan(0));
    expect(second.stops, greaterThan(0), reason: 'the failure of the first track kept the second one capturing');
  });
}

LocalAudioTrack _audioTrack(String id) => _StartedAudioTrack(id);

class _StartedAudioTrack extends LocalAudioTrack {
  int stops = 0;

  _StartedAudioTrack(String id)
    : super(
        TrackSource.microphone,
        FakeMediaStream('stream_$id'),
        FakeMediaStreamTrack(id: id, kind: 'audio'),
        const AudioCaptureOptions(),
      );

  @override
  Future<void> startCapture() async {}

  @override
  Future<bool> stop() {
    stops++;
    return super.stop();
  }
}

class _GatedAudioTrack extends _StartedAudioTrack {
  final Future<void> gate;
  int starts = 0;

  _GatedAudioTrack(super.id, this.gate);

  @override
  Future<void> startCapture() async {
    starts++;
    await gate;
  }
}

class _StopFailingAudioTrack extends _StartedAudioTrack {
  _StopFailingAudioTrack(super.id);

  @override
  Future<bool> stop() async {
    await super.stop();
    throw StateError('stop failed');
  }
}
