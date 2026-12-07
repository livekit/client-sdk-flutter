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

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/src/core/signal_client.dart' show connectivityResultsEqual;

void main() {
  test('separate lists with the same network types are equal', () {
    expect(connectivityResultsEqual([ConnectivityResult.wifi], [ConnectivityResult.wifi]), isTrue);
  });

  test('order does not matter', () {
    expect(
      connectivityResultsEqual(
        [ConnectivityResult.wifi, ConnectivityResult.vpn],
        [ConnectivityResult.vpn, ConnectivityResult.wifi],
      ),
      isTrue,
    );
  });

  test('a different network type is a change', () {
    expect(connectivityResultsEqual([ConnectivityResult.wifi], [ConnectivityResult.mobile]), isFalse);
    expect(connectivityResultsEqual([ConnectivityResult.wifi], [ConnectivityResult.none]), isFalse);
    expect(
      connectivityResultsEqual([ConnectivityResult.wifi], [ConnectivityResult.wifi, ConnectivityResult.vpn]),
      isFalse,
    );
  });

  test('empty lists are equal to each other and not to a network', () {
    expect(connectivityResultsEqual([], []), isTrue);
    expect(connectivityResultsEqual([], [ConnectivityResult.wifi]), isFalse);
  });

  test('a repeated network type is the same result', () {
    expect(
      connectivityResultsEqual([ConnectivityResult.wifi, ConnectivityResult.wifi], [ConnectivityResult.wifi]),
      isTrue,
    );
  });
}
