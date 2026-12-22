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

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/src/core/backend/backend_event_queue.dart';
import 'package:livekit_client/src/core/backend/room_backend.dart';
import 'package:livekit_client/src/core/backend/room_backend_event.dart';

void main() {
  late List<String> handled;
  late BackendEventQueue queue;

  String name(RoomBackendEvent event) => switch (event) {
    ParticipantLeft(:final identity) => identity,
    _ => event.runtimeType.toString(),
  };

  setUp(() {
    handled = [];
    queue = BackendEventQueue((event) async {
      // Yield, so a queue that runs handlers concurrently would reorder them.
      await Future<void>.delayed(Duration.zero);
      if (event case ParticipantLeft(identity: 'throws')) throw StateError('handler failed');
      handled.add(name(event));
    });
    queue
      ..hold()
      ..release();
  });

  test('handles events one at a time, in order', () async {
    for (final identity in ['a', 'b', 'c']) {
      queue.add(ParticipantLeft(ParticipantIdentity(identity)));
    }
    await queue.idle;
    expect(handled, ['a', 'b', 'c']);
  });

  test('holds events until released', () async {
    queue.hold();
    queue.add(const ParticipantLeft(ParticipantIdentity('a')));
    await pumpEventQueue();
    expect(handled, isEmpty);

    queue.release();
    await queue.idle;
    expect(handled, ['a']);
  });

  test('a throwing handler does not stop the queue', () async {
    queue.add(const ParticipantLeft(ParticipantIdentity('throws')));
    queue.add(const ParticipantLeft(ParticipantIdentity('after')));
    await queue.idle;
    expect(handled, ['after']);
  });

  test('reset drops queued events and later ones until the next hold', () async {
    queue.hold();
    queue.add(const ParticipantLeft(ParticipantIdentity('queued')));
    queue.reset();
    queue.add(const ParticipantLeft(ParticipantIdentity('late')));
    queue.hold();
    queue.add(const ParticipantLeft(ParticipantIdentity('next')));
    queue.release();
    await queue.idle;
    expect(handled, ['next']);
  });

  test('drops events before the first hold', () async {
    final fresh = BackendEventQueue((event) async => handled.add(name(event)));
    fresh.add(const ParticipantLeft(ParticipantIdentity('early')));
    await fresh.idle;
    expect(handled, isEmpty);
  });

  test('hold drops the events of the previous session', () async {
    queue.hold();
    queue.add(const ParticipantLeft(ParticipantIdentity('old')));
    queue.hold();
    queue.add(const ParticipantLeft(ParticipantIdentity('new')));
    queue.release();
    await queue.idle;
    expect(handled, ['new']);
  });
}
