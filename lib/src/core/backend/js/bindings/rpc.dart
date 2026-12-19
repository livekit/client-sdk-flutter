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

/// What localParticipant.performRpc() takes.
extension type JsPerformRpcParams._(JSObject _) implements JSObject {
  external factory JsPerformRpcParams({
    required String destinationIdentity,
    required String method,
    required String payload,
    required int responseTimeout,
  });
}

/// What a handler registered with room.registerRpcMethod() is called with.
extension type JsRpcInvocationData._(JSObject _) implements JSObject {
  external String get requestId;
  external String get callerIdentity;
  external String get payload;

  /// In milliseconds.
  external int get responseTimeout;
}

/// livekit-client's RpcError. performRpc() rejects with it, and a handler
/// must reject with it for the caller to get its code.
extension type JsRpcError._(JSObject _) implements JSObject {
  external int get code;
  external String get message;
  external String? get data;
}
