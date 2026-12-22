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
  Duration? timeout,
}) => _send(uri, networkOptions, (client) => client.get(uri, headers: headers), timeout: timeout);

Future<http.Response> sdkHttpHead(
  Uri uri, {
  Map<String, String>? headers,
  NetworkOptions networkOptions = const NetworkOptions(),
  Duration? timeout,
}) => _send(uri, networkOptions, (client) => client.head(uri, headers: headers), timeout: timeout);

/// Sends one request on a client of its own and closes the client afterwards.
///
/// On web the access token can be a query parameter of [uri], and the error of a failed request
/// repeats that URL. The SDK logs that error and throws it to the app, so a usable credential
/// would end up in app logs and error reports. The token is masked in the error the same way the
/// signalling URL log masks it.
Future<http.Response> _send(
  Uri uri,
  NetworkOptions networkOptions,
  Future<http.Response> Function(http.Client client) request, {
  Duration? timeout,
}) async {
  final client = createSdkHttpClient(networkOptions);
  try {
    final future = request(client);
    return await (timeout == null ? future : future.timeout(timeout));
  } on http.ClientException catch (error, stackTrace) {
    final masked = _maskAccessToken(error, uri);
    if (identical(masked, error)) rethrow;
    Error.throwWithStackTrace(masked, stackTrace);
  } finally {
    client.close();
  }
}

/// [error] with the access token masked in its URL and message, or [error] itself when neither
/// carries one. The token can come from the error's URL or from [requestUri], since an error may
/// carry no URL, or the URL of a redirect, while its message still repeats the request URL.
http.ClientException _maskAccessToken(http.ClientException error, Uri requestUri) {
  final uri = error.uri;
  final maskedUri = uri?.redactingAccessToken;
  var message = error.message;
  if (uri != null) message = uri.redactingAccessTokenIn(message);
  if (uri != requestUri) message = requestUri.redactingAccessTokenIn(message);
  if (identical(maskedUri, uri) && message == error.message) return error;
  if (error is http.RequestAbortedException) return http.RequestAbortedException(maskedUri);
  return http.ClientException(message, maskedUri);
}
