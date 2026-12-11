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

import 'dart:async';

import 'package:meta/meta.dart';

import '../../logger.dart';
import 'room_backend_event.dart';

/// Applies [RoomBackendEvent]s one at a time, in order.
///
/// [hold] starts a session and keeps its events back while [Room] applies the
/// join snapshot, [release] lets them through. [reset] ends the session: it
/// drops everything still queued and every event added until the next [hold].
/// A handler that throws is logged and does not stop the queue.
@internal
class BackendEventQueue {
  BackendEventQueue(this._handle);

  final Future<void> Function(RoomBackendEvent event) _handle;

  /// Bumped by [hold] and [reset]. A queued event runs only if its session is
  /// still the current one.
  int _session = 0;
  bool _open = false;
  Completer<void> _gate = Completer<void>()..complete();
  Future<void> _tail = Future<void>.value();

  /// Completes once everything queued so far was handled or dropped.
  Future<void> get idle => _tail;

  void add(RoomBackendEvent event) {
    if (!_open) return;
    final session = _session;
    final gate = _gate.future;
    _tail = _tail.then((_) => gate).then((_) async {
      if (session != _session) return;
      try {
        await _handle(event);
      } catch (error, stackTrace) {
        logger.warning('[RoomBackend] handling ${event.runtimeType} failed: $error', error, stackTrace);
      }
    });
  }

  /// Starts a new session whose events wait for [release]. Events of the
  /// previous session are dropped.
  void hold() {
    reset();
    _open = true;
    _gate = Completer<void>();
  }

  void release() {
    if (!_gate.isCompleted) _gate.complete();
  }

  /// Drops every queued event and the ones added until the next [hold].
  void reset() {
    _session++;
    _open = false;
    release();
  }
}
