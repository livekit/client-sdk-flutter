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

import '../core/room.dart';
import '../track/options.dart';
import 'telemetry.dart';

// The Rust core is a native library the web cannot load: no Room ever gets a session.

RoomTelemetry? createRoomTelemetry(Room room) => null;

Future<void> disableTelemetry() async {}

void captureFailed(LocalTrackOptions options, Object error) {}

void audioRouteChanged(List<String> outputs) {}
