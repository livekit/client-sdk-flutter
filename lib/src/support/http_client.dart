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

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../options.dart';
import '../utils.dart';
import 'http_client/io.dart' if (dart.library.js_interop) 'http_client/web.dart' as impl;

/// Replaces the HTTP client the SDK builds, so tests can answer the requests
/// the SDK makes on its own, such as the validate call after a failed connect.
@visibleForTesting
http.Client Function(NetworkOptions networkOptions)? sdkHttpClientFactoryForTesting;

http.Client createSdkHttpClient(NetworkOptions networkOptions) =>
    sdkHttpClientFactoryForTesting?.call(networkOptions) ?? impl.createSdkHttpClient(networkOptions);

Future<http.Response> sdkHttpGet(
  Uri uri, {
  Map<String, String>? headers,
  NetworkOptions networkOptions = const NetworkOptions(),
}) async {
  final client = createSdkHttpClient(networkOptions);
  try {
    return await _redactingAccessToken(() => client.get(uri, headers: headers));
  } finally {
    client.close();
  }
}

Future<http.Response> sdkHttpHead(
  Uri uri, {
  Map<String, String>? headers,
  NetworkOptions networkOptions = const NetworkOptions(),
}) async {
  final client = createSdkHttpClient(networkOptions);
  try {
    return await _redactingAccessToken(() => client.head(uri, headers: headers));
  } finally {
    client.close();
  }
}

/// Runs [request] and masks the access token in the error of a failed request.
///
/// On web the token can be a query parameter of the request URL, and the error of a failed
/// request repeats that URL. The SDK logs that error and throws it to the app, so a usable
/// credential would end up in app logs and error reports. The token is masked the same way the
/// signalling URL log masks it. An error whose URL carries no token is rethrown as it is.
Future<T> _redactingAccessToken<T>(Future<T> Function() request) async {
  try {
    return await request();
  } on http.ClientException catch (error, stackTrace) {
    final uri = error.uri;
    final token = uri?.accessToken;
    if (uri == null || token == null) rethrow;
    final redactedUri = uri.redactingAccessToken;
    final redacted = error is http.RequestAbortedException
        ? http.RequestAbortedException(redactedUri)
        : http.ClientException(
            token.isEmpty ? error.message : error.message.replaceAll(token, '<redacted>'),
            redactedUri,
          );
    Error.throwWithStackTrace(redacted, stackTrace);
  }
}
