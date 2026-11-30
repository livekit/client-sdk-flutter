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

/// Ends a running operation early, from outside of it.
///
/// The first [abort] wins and later ones are ignored. The abort stays set, so a wait that starts
/// after it still sees it, which an event fired once would miss.
@internal
class AbortToken {
  final _completer = Completer<Never>()..future.ignore();
  Exception? _reason;

  /// Whether [abort] was called.
  bool get isAborted => _reason != null;

  /// The reason of the first [abort], null before it.
  Exception? get reason => _reason;

  /// Fails with the reason once aborted.
  Future<Never> get future => _completer.future;

  /// Aborts with [reason], unless already aborted.
  void abort(Exception reason) {
    if (_reason != null) return;
    _reason = reason;
    _completer.completeError(reason);
  }

  /// Throws the reason once aborted.
  void throwIfAborted() {
    final reason = _reason;
    if (reason != null) throw reason;
  }

  /// Completes like [future], or fails with the reason once aborted. An abort that came first wins
  /// even over a [future] that already completed. [future] itself is not cancelled, a wait with
  /// its own timeout keeps running until it ends.
  Future<T> guard<T>(Future<T> future) {
    final reason = _reason;
    if (reason != null) {
      future.ignore();
      return Future.error(reason);
    }
    return Future.any([future, this.future]);
  }
}
