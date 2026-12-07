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

import 'package:livekit_client/livekit_client.dart';

void main() {
  test('MediaDevice compares every field by value', () {
    // Not const: identical const instances would compare equal without ==.
    final a = MediaDevice('id', 'Mic', 'audioinput', 'group');
    final b = MediaDevice('id', 'Mic', 'audioinput', 'group');

    expect(a, b);
    expect(a.hashCode, b.hashCode);
    expect(a, isNot(MediaDevice('other', 'Mic', 'audioinput', 'group')));
    expect(a, isNot(MediaDevice('id', 'Speaker', 'audioinput', 'group')));
    expect(a, isNot(MediaDevice('id', 'Mic', 'audiooutput', 'group')));
    expect(a, isNot(MediaDevice('id', 'Mic', 'audioinput', 'other')));
    expect(a, isNot(MediaDevice('id', 'Mic', 'audioinput', null)));
  });

  test('MediaDevice compared with another type is not equal and does not throw', () {
    final device = MediaDevice('id', 'Mic', 'audioinput', null);
    final Object other = 'id';

    expect(device == other, isFalse);
    // contains compares with the list element on the left, so this calls
    // MediaDevice.== with a String.
    expect(<Object>[device].contains(other), isFalse);
  });
}
