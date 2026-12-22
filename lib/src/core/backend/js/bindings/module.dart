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
import 'dart:js_interop_unsafe';
import 'dart:ui_web' as ui_web;

import 'package:web/web.dart' as web;

import '../../../../livekit.dart' show LiveKitClient;
import 'data_stream.dart';
import 'e2ee.dart';
import 'options.dart';
import 'room.dart';
import 'rpc.dart';

/// The livekit-client build shipped with this package as a web-only asset.
/// `scripts/fetch_livekit_js.sh` writes it, keep both in sync.
const kBundledLiveKitJsVersion = '2.26.2';

const _assetKey = 'packages/livekit_client/assets/js/livekit-client.esm.js';
const _e2eeWorkerAssetKey = 'packages/livekit_client/assets/js/livekit-client.e2ee.worker.js';

/// Overrides where the module is loaded from, for apps that host or pin it
/// themselves.
const _moduleUrlOverride = String.fromEnvironment('LIVEKIT_JS_URL');

/// Overrides where the E2EE worker is loaded from. It must be the worker of
/// the same livekit-client version as the module.
const _e2eeWorkerUrlOverride = String.fromEnvironment('LIVEKIT_JS_E2EE_WORKER_URL');

/// The exports of the livekit-client ES module.
extension type JsLiveKitModule._(JSObject _) implements JSObject {
  external String get version;
  external void setWrapperSdkInfo(JsWrapperSdkInfo info);
  external void setLogLevel(String level);

  @JS('Room')
  external JSFunction get roomClass;

  @JS('ConnectionError')
  external JSFunction get connectionErrorClass;

  @JS('BaseKeyProvider')
  external JSFunction get baseKeyProviderClass;

  @JS('RpcError')
  external JSFunction get rpcErrorClass;

  /// Whether this browser can encrypt media.
  external bool isE2EESupported();

  JsRoom createRoom(JsRoomOptions options) => roomClass.callAsConstructor<JsRoom>(options);

  JsRpcError createRpcError(int code, String message, String? data) =>
      rpcErrorClass.callAsConstructor<JsRpcError>(code.toJS, message.toJS, data?.toJS);

  JsBaseKeyProvider createKeyProvider(JsKeyProviderOptions options) =>
      baseKeyProviderClass.callAsConstructor<JsBaseKeyProvider>(options);
}

/// Starts iterating [reader], as for await does.
JsAsyncIterator asyncIteratorOf(JsStreamReader reader) =>
    reader.callMethod<JsAsyncIterator>(((globalContext['Symbol'] as JSObject)['asyncIterator'])!);

/// Loads livekit-client once per page.
abstract final class LiveKitJs {
  /// Starts a worker for one room's encryption.
  static web.Worker createE2EEWorker() {
    final url = _e2eeWorkerUrlOverride.isNotEmpty
        ? _e2eeWorkerUrlOverride
        : Uri.base.resolve(ui_web.assetManager.getAssetUrl(_e2eeWorkerAssetKey)).toString();
    return web.Worker(url.toJS, web.WorkerOptions(type: 'module'));
  }

  static Future<JsLiveKitModule>? _module;

  static Future<JsLiveKitModule> load() => _module ??= _load().catchError((Object error) {
    // Let a later attempt try again, for example after a network error.
    _module = null;
    throw error;
  });

  static Future<JsLiveKitModule> _load() async {
    final url = _moduleUrlOverride.isNotEmpty
        ? _moduleUrlOverride
        : Uri.base.resolve(ui_web.assetManager.getAssetUrl(_assetKey)).toString();
    final module = (await importModule(url.toJS).toDart) as JsLiveKitModule;
    // The server should see this client as the Flutter SDK. livekit-client
    // moves its own version to ClientInfo.other_sdks.
    module.setWrapperSdkInfo(JsWrapperSdkInfo(sdk: 'FLUTTER', version: LiveKitClient.version));
    module.setLogLevel('warn');
    return module;
  }
}
