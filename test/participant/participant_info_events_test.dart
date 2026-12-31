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
import 'package:livekit_client/src/types/attribute_change.dart';
import '../mock/e2e_container.dart';

lk_models.ParticipantInfo _info({
  String identity = 'remote',
  String sid = 'PA_remote',
  int version = 1,
  String metadata = '',
  Map<String, String> attributes = const {},
  bool canPublish = false,
  lk_models.ParticipantInfo_Kind kind = lk_models.ParticipantInfo_Kind.STANDARD,
}) => lk_models.ParticipantInfo(
  sid: sid,
  identity: identity,
  version: version,
  kind: kind,
  state: lk_models.ParticipantInfo_State.ACTIVE,
  metadata: metadata,
  attributes: attributes.entries,
  permission: lk_models.ParticipantPermission(canPublish: canPublish),
);

List<int> _update(List<lk_models.ParticipantInfo> participants) =>
    lk_rtc.SignalResponse(update: lk_rtc.ParticipantUpdate(participants: participants)).writeToBuffer();

/// Waits for the next [E] on the room. Set it up before sending the update.
Future<E> _next<E extends RoomEvent>(Room room, {bool Function(E)? filter}) =>
    room.events.waitFor<E>(duration: const Duration(seconds: 2), filter: filter);

bool _isInfoChangeEvent(RoomEvent event) =>
    event is ParticipantMetadataUpdatedEvent ||
    event is ParticipantAttributesChanged ||
    event is ParticipantPermissionsUpdatedEvent;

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

  group('diffAttributes', () {
    test('types each added, updated and removed key', () {
      expect(
        diffAttributes({'a': '1', 'b': '2', 'c': '3'}, {'a': '1', 'b': '20', 'd': '4'}),
        {
          'b': const AttributeUpdated(oldValue: '2', newValue: '20'),
          'c': const AttributeRemoved('3'),
          'd': const AttributeAdded('4'),
        },
      );
    });

    test('is empty when nothing changed', () {
      expect(diffAttributes({'a': '1'}, {'a': '1'}), isEmpty);
    });

    test('maps to new values with a removed key as an empty string', () {
      final changes = diffAttributes({'a': '1', 'b': '2'}, {'a': '10', 'c': '3'});
      expect(changes.toAttributeValues(), {'a': '10', 'b': '', 'c': '3'});
    });
  });

  /// Adds the default remote participant and waits until the room has it.
  Future<RemoteParticipant> join({String metadata = '', Map<String, String> attributes = const {}}) async {
    final connected = _next<ParticipantConnectedEvent>(room);
    container.wsConnector.onData(_update([_info(metadata: metadata, attributes: attributes)]));
    return (await connected).participant;
  }

  test('a remote joining with metadata, attributes and permissions emits no change events', () async {
    await container.connectRoom();
    final changes = <RoomEvent>[];
    room.events.listen((event) {
      if (_isInfoChangeEvent(event)) changes.add(event);
    });

    final connected = _next<ParticipantConnectedEvent>(room);
    container.wsConnector.onData(
      _update([
        _info(metadata: 'md', attributes: {'a': '1'}, canPublish: true),
      ]),
    );
    // Events are delivered in order, so any change event emitted while the
    // participant was built has been delivered by now.
    final event = await connected;

    expect(changes, isEmpty, reason: 'initial values arrive with the join, they are not changes');
    expect(event.participant.metadata, 'md');
    expect(event.participant.attributes, {'a': '1'});
    expect(event.participant.permissions.canPublish, isTrue);
  });

  test('a remote joining active emits the state event once it is registered', () async {
    await container.connectRoom();
    final states = <ParticipantStateUpdatedEvent>[];
    var registered = false;
    Map<String, String>? attributesSeen;
    room.events.on<ParticipantStateUpdatedEvent>((event) {
      // The agent session and the pre-connect audio buffer react to this
      // event, so the participant must be registered with its attributes.
      registered = room.remoteParticipants.containsKey('remote');
      attributesSeen = Map.of(event.participant.attributes);
      states.add(event);
    });

    final connected = _next<ParticipantConnectedEvent>(room);
    container.wsConnector.onData(
      _update([
        _info(kind: lk_models.ParticipantInfo_Kind.AGENT, attributes: {'lk.agent.state': 'listening'}),
      ]),
    );
    await connected;

    expect(states, hasLength(1));
    expect(states.single.state, ParticipantState.active);
    expect(states.single.participant.kind, ParticipantKind.AGENT);
    expect(registered, isTrue);
    expect(attributesSeen, {'lk.agent.state': 'listening'});
  });

  test('the local participant reports its initial state after the room assigns it', () async {
    final state = _next<ParticipantStateUpdatedEvent>(room, filter: (event) => event.participant is LocalParticipant);
    var assigned = false;
    room.events.on<ParticipantStateUpdatedEvent>((event) {
      if (event.participant is LocalParticipant) {
        assigned = identical(room.localParticipant, event.participant);
      }
    });

    await container.connectRoom();
    await state;

    expect(assigned, isTrue);
  });

  test('clearing remote metadata emits the event and clears the value', () async {
    await container.connectRoom();
    final participant = await join(metadata: 'md');

    final cleared = _next<ParticipantMetadataUpdatedEvent>(room);
    container.wsConnector.onData(_update([_info(version: 2)]));

    expect((await cleared).metadata, '');
    expect(participant.metadata, isNull);
  });

  test('metadata set again after a clear emits the new value', () async {
    await container.connectRoom();
    final participant = await join(metadata: 'md');

    final events = <ParticipantMetadataUpdatedEvent>[];
    room.events.on<ParticipantMetadataUpdatedEvent>(events.add);

    final cleared = _next<ParticipantMetadataUpdatedEvent>(room);
    container.wsConnector.onData(_update([_info(version: 2)]));
    await cleared;
    final setAgain = _next<ParticipantMetadataUpdatedEvent>(room);
    container.wsConnector.onData(_update([_info(version: 3, metadata: 'md2')]));
    await setAgain;

    expect(events.map((e) => e.metadata), ['', 'md2']);
    expect(participant.metadata, 'md2');
  });

  test('a remote without metadata keeps null metadata and emits nothing for it', () async {
    await container.connectRoom();
    final participant = await join();
    final events = <ParticipantMetadataUpdatedEvent>[];
    room.events.on<ParticipantMetadataUpdatedEvent>(events.add);

    // The attribute change is a marker: attributes are applied after the
    // metadata, so any metadata event from this update came before it.
    final marker = _next<ParticipantAttributesChanged>(room);
    container.wsConnector.onData(
      _update([
        _info(version: 2, attributes: {'a': '1'}),
      ]),
    );
    await marker;

    expect(events, isEmpty);
    expect(participant.metadata, isNull);
  });

  test('a remote metadata change emits the new value', () async {
    await container.connectRoom();
    final participant = await join(metadata: 'md1');

    final changed = _next<ParticipantMetadataUpdatedEvent>(room);
    container.wsConnector.onData(_update([_info(version: 2, metadata: 'md2')]));

    expect((await changed).metadata, 'md2');
    expect(participant.metadata, 'md2');
  });

  test('removing a remote attribute reports it as an empty string', () async {
    await container.connectRoom();
    final participant = await join(attributes: {'a': '1', 'b': '2'});

    final changed = _next<ParticipantAttributesChanged>(room);
    container.wsConnector.onData(
      _update([
        _info(version: 2, attributes: {'a': '1'}),
      ]),
    );

    expect((await changed).attributes, {'b': ''});
    expect(participant.attributes, {'a': '1'});
  });

  test('unchanged attributes with a newer version emit nothing', () async {
    await container.connectRoom();
    await join(attributes: {'a': '1'});
    final events = <ParticipantAttributesChanged>[];
    room.events.on<ParticipantAttributesChanged>(events.add);

    // The permissions change is a marker: permissions are applied after the
    // attributes, so any attributes event from this update came before it.
    final marker = _next<ParticipantPermissionsUpdatedEvent>(room);
    container.wsConnector.onData(
      _update([
        _info(version: 2, canPublish: true, attributes: {'a': '1'}),
      ]),
    );
    await marker;

    expect(events, isEmpty);
  });

  test('clearing local metadata emits the event and clears the value', () async {
    await container.connectRoom();
    final local = room.localParticipant!;
    final events = <ParticipantMetadataUpdatedEvent>[];
    local.events.on<ParticipantMetadataUpdatedEvent>(events.add);

    final set = _next<ParticipantMetadataUpdatedEvent>(room);
    container.wsConnector.onData(
      _update([_info(identity: local.identity, sid: local.sid, version: 100, metadata: 'md')]),
    );
    await set;
    final cleared = _next<ParticipantMetadataUpdatedEvent>(room);
    container.wsConnector.onData(_update([_info(identity: local.identity, sid: local.sid, version: 101)]));
    await cleared;

    expect(events.map((e) => e.metadata), ['md', '']);
    expect(local.metadata, isNull);
  });
}
