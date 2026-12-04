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

import 'package:meta/meta.dart';

import 'backend_io.dart' if (dart.library.js_interop) 'backend_web.dart' as impl;
import 'room_backend.dart';

/// The backend [Room] uses on this platform, or null for the Dart engine.
///
/// Native platforms return null. The web returns the livekit-client backend
/// unless the app is built with
/// `--dart-define=LIVEKIT_WEB_DART_ENGINE=true`.
@internal
RoomBackend? createPlatformRoomBackend(RoomBackendDelegate delegate) => impl.createPlatformRoomBackend(delegate);
