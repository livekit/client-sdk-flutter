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

/// A JS Error.
extension type JsError._(JSObject _) implements JSObject {
  external String? get message;
}

/// livekit-client's ConnectionError, what a failed connect rejects with.
extension type JsConnectionError._(JSObject _) implements JSObject {
  external String? get message;
  external int? get status;

  /// A ConnectionErrorReason value. livekit-client copies it from the error
  /// that ended a connect attempt, while reasonName keeps the name of the
  /// reason it was created with, so only this one is current.
  @JS('reason')
  external int? get _reason;

  JsConnectionErrorReason? get reason {
    final value = _reason;
    if (value == null || value < 0 || value >= JsConnectionErrorReason.values.length) return null;
    return JsConnectionErrorReason.values[value];
  }
}

/// livekit-client's ConnectionErrorReason, a numeric enum, in value order.
enum JsConnectionErrorReason {
  notAllowed,
  serverUnreachable,
  internalError,
  cancelled,
  leaveRequest,
  timeout,
  webSocket,
  serviceNotFound,
}
