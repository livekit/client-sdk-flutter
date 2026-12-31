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

@Timeout(Duration(seconds: 10))
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';

lk_models.ParticipantInfo _info({
  String identity = 'remote',
  String sid = 'PA_remote',
  int version = 1,
  bool canSubscribe = false,
  bool canPublish = false,
  bool canPublishData = false,
  bool hidden = false,
  bool canUpdateMetadata = false,
  List<lk_models.TrackSource> canPublishSources = const [],
}) => lk_models.ParticipantInfo(
  sid: sid,
  identity: identity,
  version: version,
  state: lk_models.ParticipantInfo_State.ACTIVE,
  permission: lk_models.ParticipantPermission(
    canSubscribe: canSubscribe,
    canPublish: canPublish,
    canPublishData: canPublishData,
    hidden: hidden,
    canUpdateMetadata: canUpdateMetadata,
    canPublishSources: canPublishSources,
  ),
);

/// Builds a [lk_models.ParticipantInfo] for [participant] that keeps every
/// permission value it currently has, except the ones passed explicitly.
lk_models.ParticipantInfo _infoFor(Participant participant, {int version = 1, bool? canPublish}) {
  final current = participant.permissions;
  return _info(
    identity: participant.identity,
    sid: participant.sid,
    version: version,
    canSubscribe: current.canSubscribe,
    canPublish: canPublish ?? current.canPublish,
    canPublishData: current.canPublishData,
    hidden: current.hidden,
    canUpdateMetadata: current.canUpdateMetadata,
    canPublishSources: current.canPublishSources,
  );
}

List<int> _update(List<lk_models.ParticipantInfo> participants) =>
    lk_rtc.SignalResponse(update: lk_rtc.ParticipantUpdate(participants: participants)).writeToBuffer();

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 50));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;

  setUp(() {
    container = E2EContainer();
    room = container.room;
  });

  tearDown(() async {
    await container.dispose();
  });

  group('ParticipantPermissions', () {
    test('compares by value', () {
      // Not const: identical const instances would compare equal without ==.
      final a = ParticipantPermissions(canPublish: true, canSubscribe: true);
      final b = ParticipantPermissions(canPublish: true, canSubscribe: true);
      final c = ParticipantPermissions(canPublish: false, canSubscribe: true);

      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(c));
    });

    test('compares canPublishSources by value', () {
      final camera = ParticipantPermissions(
        canPublish: true,
        canPublishSources: [lk_models.TrackSource.CAMERA],
      );
      final sameCamera = ParticipantPermissions(
        canPublish: true,
        canPublishSources: [lk_models.TrackSource.CAMERA],
      );
      final cameraAndMic = ParticipantPermissions(
        canPublish: true,
        canPublishSources: [lk_models.TrackSource.CAMERA, lk_models.TrackSource.MICROPHONE],
      );
      final noSources = ParticipantPermissions(canPublish: true);

      expect(camera, sameCamera);
      expect(camera.hashCode, sameCamera.hashCode);
      expect(camera, isNot(cameraAndMic));
      expect(camera, isNot(noSources));
    });
  });

  test('a remote participant permission change emits the event', () async {
    await container.connectRoom();
    final events = <ParticipantPermissionsUpdatedEvent>[];
    room.events.on<ParticipantPermissionsUpdatedEvent>(events.add);

    container.wsConnector.onData(_update([_info(version: 1)]));
    await _settle();
    expect(events, isEmpty, reason: 'joining with the default permissions changes nothing');

    container.wsConnector.onData(
      _update([
        _info(version: 2, canPublish: true, canPublishSources: [lk_models.TrackSource.CAMERA]),
      ]),
    );
    await _settle();

    expect(events, hasLength(1));
    final event = events.single;
    expect(event.participant.identity, 'remote');
    expect(event.oldPermissions.canPublish, isFalse);
    expect(event.permissions.canPublish, isTrue);
    expect(event.permissions.canPublishSources, [lk_models.TrackSource.CAMERA]);
  });

  test('a remote participant emits on its own event emitter too', () async {
    await container.connectRoom();
    container.wsConnector.onData(_update([_info(version: 1)]));
    await _settle();

    final participant = room.remoteParticipants['remote']!;
    final events = <ParticipantPermissionsUpdatedEvent>[];
    participant.events.on<ParticipantPermissionsUpdatedEvent>(events.add);

    container.wsConnector.onData(_update([_info(version: 2, canPublishData: true)]));
    await _settle();

    expect(events, hasLength(1));
    expect(events.single.participant, same(participant));
    expect(events.single.permissions.canPublishData, isTrue);
  });

  test('an unchanged remote permission value does not emit the event', () async {
    await container.connectRoom();
    final events = <ParticipantPermissionsUpdatedEvent>[];
    room.events.on<ParticipantPermissionsUpdatedEvent>(events.add);

    container.wsConnector.onData(_update([_info(version: 1, canPublish: true)]));
    await _settle();
    expect(events, isEmpty, reason: 'initial permissions are not a change');

    // Same values, newer version, so the update is applied but nothing changed.
    container.wsConnector.onData(_update([_info(version: 2, canPublish: true)]));
    await _settle();

    expect(events, isEmpty);
    expect(room.remoteParticipants['remote']!.permissions.canPublish, isTrue);
  });

  test('a remote participant joining with permissions emits nothing', () async {
    await container.connectRoom();
    final events = <ParticipantPermissionsUpdatedEvent>[];
    room.events.on<ParticipantPermissionsUpdatedEvent>(events.add);

    final connected = room.events.waitFor<ParticipantConnectedEvent>(
      duration: const Duration(seconds: 1),
    );
    container.wsConnector.onData(
      _update([_info(version: 1, canSubscribe: true, canPublish: true)]),
    );
    await connected;
    await _settle();

    // The grant arrives with the join, before the room registers the
    // participant, so it must not be reported as a permission change.
    expect(events, isEmpty);
    final participant = room.remoteParticipants['remote']!;
    expect(participant.permissions.canSubscribe, isTrue);
    expect(participant.permissions.canPublish, isTrue);
  });

  test('the local participant emits only when the permission values change', () async {
    await container.connectRoom();
    final local = room.localParticipant!;
    final events = <ParticipantPermissionsUpdatedEvent>[];
    local.events.on<ParticipantPermissionsUpdatedEvent>(events.add);

    // Identical values arrive with a newer version: nothing changed, no event.
    container.wsConnector.onData(_update([_infoFor(local, version: 100)]));
    await _settle();
    expect(events, isEmpty);

    container.wsConnector.onData(_update([_infoFor(local, version: 101, canPublish: true)]));
    await _settle();

    expect(events, hasLength(1));
    expect(events.single.participant, same(local));
    expect(events.single.oldPermissions.canPublish, isFalse);
    expect(events.single.permissions.canPublish, isTrue);
  });
}
