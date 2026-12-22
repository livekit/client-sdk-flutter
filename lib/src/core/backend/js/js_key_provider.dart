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

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import '../../../e2ee/key_provider.dart';
import 'livekit_js.dart';

/// Hands the keys of a Dart [BaseKeyProvider] to the livekit-client key
/// provider of one room.
///
/// Keys are imported as PBKDF2 key material from their raw bytes, as the Dart
/// engine's worker and the native SDKs do. livekit-client's own helpers would
/// encode a string as UTF-8 or use HKDF for raw bytes.
class JsKeyProviderBackend implements KeyProviderBackend {
  JsKeyProviderBackend(this.keyProvider);

  final JsBaseKeyProvider keyProvider;

  static const _ratchetTimeout = Duration(seconds: 5);

  /// One ratchet at a time, so a result is matched to its request.
  Future<void> _ratchets = Future<void>.value();

  static JsKeyProviderOptions optionsOf(BaseKeyProvider provider) => JsKeyProviderOptions(
    sharedKey: provider.options.sharedKey,
    ratchetSalt: String.fromCharCodes(provider.options.ratchetSalt),
    ratchetWindowSize: provider.options.ratchetWindowSize,
    failureTolerance: provider.options.failureTolerance,
    keyringSize: provider.options.keyRingSize,
  );

  @override
  Future<void> setKey(Uint8List key, {String? participantId, required int keyIndex}) async {
    final material = await web.window.crypto.subtle
        .importKey('raw', key.toJS, 'PBKDF2'.toJS, false, ['deriveBits'.toJS, 'deriveKey'.toJS].toJS)
        .toDart;
    keyProvider.setEncryptionKey(material, participantId, keyIndex);
  }

  @override
  Future<Uint8List> ratchetKey({String? participantId, required int keyIndex}) {
    final result = _ratchets.then((_) => _ratchet(participantId, keyIndex));
    _ratchets = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<Uint8List> _ratchet(String? participantId, int keyIndex) async {
    final ratcheted = Completer<Uint8List>();
    // The worker also reports keys it ratchets on its own after decryption
    // failures. A shared key is reported without a participant.
    final listener = keyProvider.onKeyRatcheted((result, identity, index) {
      if (ratcheted.isCompleted) return;
      if (index != null && index != keyIndex) return;
      if (participantId != null && identity != null && identity != participantId) return;
      ratcheted.complete(result.chainKey.toDart.asUint8List());
    });
    try {
      keyProvider.ratchetKey(participantId, keyIndex);
      return await ratcheted.future.timeout(_ratchetTimeout);
    } finally {
      keyProvider.off('keyRatcheted', listener);
    }
  }
}
