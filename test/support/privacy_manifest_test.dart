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

@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS and macOS ship the same privacy manifest', () {
    // SwiftPM cannot process a symlinked resource from a plugin package: each platform has a copy.
    final ios = File('ios/livekit_client/Sources/livekit_client/Resources/PrivacyInfo.xcprivacy');
    final macos = File('macos/livekit_client/Sources/livekit_client/Resources/PrivacyInfo.xcprivacy');
    expect(macos.readAsStringSync(), ios.readAsStringSync());
  });
}
