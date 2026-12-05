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

import 'dart:js_interop';

/// livekit-client's ConnectionError, what a failed connect rejects with.
extension type JsConnectionError._(JSObject _) implements JSObject {
  external String? get message;
  external int? get status;

  /// The ConnectionErrorReason name, for example 'NotAllowed'.
  external String? get reasonName;
}
