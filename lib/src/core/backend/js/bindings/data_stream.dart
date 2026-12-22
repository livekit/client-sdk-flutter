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

/// A stream's info, as a reader or writer has it.
extension type JsStreamInfo._(JSObject _) implements JSObject {
  external String get id;
  external String get mimeType;
  external String get topic;

  /// Milliseconds since the epoch.
  external double get timestamp;
  external double? get size;
  external JSObject? get attributes;

  /// An Encryption_Type value.
  external int? get encryptionType;
}

extension type JsTextStreamInfo._(JSObject _) implements JsStreamInfo {
  external JSArray<JSString>? get attachedStreamIds;
}

extension type JsByteStreamInfo._(JSObject _) implements JsStreamInfo {
  external String? get name;
}

/// An incoming text or byte stream. It is an async iterable of strings or
/// Uint8Arrays, see asyncIteratorOf in module.dart.
extension type JsStreamReader._(JSObject _) implements JSObject {
  external JsStreamInfo get info;
}

extension type JsAsyncIterator._(JSObject _) implements JSObject {
  external JSPromise<JsIteratorResult> next();

  /// Ends the iteration early.
  @JS('return')
  external JSPromise<JSAny?> stop();
}

extension type JsIteratorResult._(JSObject _) implements JSObject {
  external bool? get done;
  external JSAny? get value;
}

/// The second argument of a stream handler.
extension type JsStreamSender._(JSObject _) implements JSObject {
  external String get identity;
}

/// What streamText() and streamBytes() resolve with.
extension type JsStreamWriter._(JSObject _) implements JSObject {
  external JsStreamInfo get info;

  /// A string for a text stream, a Uint8Array for a byte stream.
  external JSPromise<JSAny?> write(JSAny chunk);
  external JSPromise<JSAny?> close();
}

/// livekit-client's DataStreamError.
extension type JsDataStreamError._(JSObject _) implements JSObject {
  external String? get message;

  /// The DataStreamErrorReason name.
  external String? get reasonName;
}
