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

import 'package:web/web.dart' as web;

import '../../../../logger.dart';

/// livekit-client's KeyProviderOptions. All fields are sent, Dart's
/// KeyProviderOptions has a value for each.
extension type JsKeyProviderOptions._(JSObject _) implements JSObject {
  external factory JsKeyProviderOptions({
    required bool sharedKey,
    required String ratchetSalt,
    required int ratchetWindowSize,
    required int failureTolerance,
    required int keyringSize,
  });
}

/// The ratcheted key the worker reports.
extension type JsRatchetResult._(JSObject _) implements JSObject {
  /// The new key, which other participants can be given.
  external JSArrayBuffer get chainKey;
}

/// livekit-client's BaseKeyProvider. The room's E2EE manager posts the keys
/// set on it to the worker.
extension type JsBaseKeyProvider._(JSObject _) implements JSObject {
  /// Protected in livekit-client, it is the hook its own key providers use to
  /// hand a derived key to the room.
  @JS('onSetEncryptionKey')
  external void setEncryptionKey(web.CryptoKey key, [String? participantIdentity, int? keyIndex]);

  external void ratchetKey([String? participantIdentity, int? keyIndex]);

  external void on(String event, JSFunction listener);
  external void off(String event, JSFunction listener);
}

/// The listener for KeyProviderEvent.KeyRatcheted, which livekit-client emits
/// with the result, the participant identity and the key index.
typedef JsKeyRatchetedListener = void Function(JsRatchetResult result, String? participantIdentity, int? keyIndex);

extension JsKeyProviderEvents on JsBaseKeyProvider {
  /// Returns the function to pass to [off].
  JSFunction onKeyRatcheted(JsKeyRatchetedListener listener) {
    final function = ((JsRatchetResult result, JSString? participantIdentity, JSNumber? keyIndex) {
      try {
        listener(result, participantIdentity?.toDart, keyIndex?.toDartInt);
      } catch (error, stackTrace) {
        logger.warning('[JsRoomBackend] keyRatcheted listener failed: $error', error, stackTrace);
      }
    }).toJS;
    on('keyRatcheted', function);
    return function;
  }
}

/// The encryption room option: the key provider and the worker that does the
/// encryption. livekit-client terminates the worker when the room is disposed.
extension type JsE2EEOptions._(JSObject _) implements JSObject {
  external factory JsE2EEOptions({required JsBaseKeyProvider keyProvider, required web.Worker worker});
}
