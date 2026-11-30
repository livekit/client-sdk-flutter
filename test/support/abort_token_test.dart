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

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/src/support/abort_token.dart';

void main() {
  test('the first reason wins', () {
    final token = AbortToken();
    expect(token.isAborted, isFalse);
    token.throwIfAborted();

    token
      ..abort(Exception('first'))
      ..abort(Exception('second'));
    expect(token.isAborted, isTrue);
    expect(token.throwIfAborted, throwsA(isA<Exception>().having((e) => '$e', 'reason', contains('first'))));
  });

  test('a wait that starts after the abort still ends', () async {
    final token = AbortToken()..abort(Exception('gone'));
    await expectLater(token.guard(Completer<void>().future), throwsA(isA<Exception>()));
  });

  test('guard completes like the guarded future while not aborted', () async {
    final token = AbortToken();
    expect(await token.guard(Future.value(7)), 7);
  });

  test('an abort during a guarded wait ends it', () async {
    final token = AbortToken();
    final wait = token.guard(Completer<void>().future);
    token.abort(Exception('gone'));
    await expectLater(wait, throwsA(isA<Exception>()));
  });

  test('an abort wins over a value that is ready but not yet seen', () async {
    final token = AbortToken();
    final value = Completer<int>();
    final wait = token.guard(value.future);
    value.complete(7);
    token.abort(Exception('gone'));
    await expectLater(wait, throwsA(isA<Exception>()));
  });

  test('an earlier abort wins over a future that already completed', () async {
    final done = Future.value(7);
    await done;
    final token = AbortToken()..abort(Exception('gone'));
    await Future<void>.delayed(Duration.zero);
    await expectLater(token.guard(done), throwsA(isA<Exception>()));
  });

  test('an error of the guarded future that comes first stays its own', () async {
    final token = AbortToken();
    final value = Completer<int>();
    final wait = token.guard(value.future);
    value.completeError(StateError('own'));
    token.abort(Exception('gone'));
    await expectLater(wait, throwsA(isA<StateError>()));
  });

  test('an abort nobody waits for is not an unhandled error', () async {
    AbortToken().abort(Exception('gone'));
    await Future<void>.delayed(Duration.zero);
  });
}
