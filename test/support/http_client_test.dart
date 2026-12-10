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

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:livekit_client/src/support/http_client.dart';

const _token = 'header.payload.signature';

// The validate request a failed connect makes on web, with the token in the query.
final _validateUri = Uri.parse('https://example.com/rtc/validate?access_token=$_token&auto_subscribe=1');

Never _failRequest(Uri url) => throw http.ClientException('Failed to fetch', url);

void main() {
  tearDown(() => sdkHttpClientFactoryForTesting = null);

  void failWith(Object Function(http.Request request) error) {
    sdkHttpClientFactoryForTesting = (_) => MockClient((request) async => throw error(request));
  }

  Future<http.ClientException> caught(Future<Object?> Function() request) async {
    try {
      await request();
    } on http.ClientException catch (e) {
      return e;
    }
    fail('the request did not fail with a ClientException');
  }

  test('a failed GET does not carry the token in its error', () async {
    failWith((request) => http.ClientException('Failed to fetch', request.url));

    final error = await caught(() => sdkHttpGet(_validateUri));

    expect(error.toString(), isNot(contains(_token)));
    expect(error.uri?.queryParameters['access_token'], '<redacted>');
    // The rest of the URL stays useful for debugging.
    expect(error.uri?.host, 'example.com');
    expect(error.uri?.path, '/rtc/validate');
    expect(error.uri?.queryParameters['auto_subscribe'], '1');
    expect(error.message, 'Failed to fetch');
  });

  test('a failed HEAD does not carry the token in its error', () async {
    failWith((request) => http.ClientException('Failed to fetch', request.url));

    final error = await caught(() => sdkHttpHead(_validateUri));

    expect(error.toString(), isNot(contains(_token)));
  });

  test('the token is masked in the error message too', () async {
    failWith((request) => http.ClientException('could not reach ${request.url}', request.url));

    final error = await caught(() => sdkHttpGet(_validateUri));

    expect(error.message, isNot(contains(_token)));
    expect(error.toString(), isNot(contains(_token)));
  });

  test('the token is masked in the message of an error that carries no URL', () async {
    failWith((request) => http.ClientException('could not reach ${request.url}'));

    final error = await caught(() => sdkHttpGet(_validateUri));

    expect(error.uri, isNull);
    expect(error.message, isNot(contains(_token)));
  });

  test('a token that the URL percent-encodes is masked too', () async {
    const token = 'a/b+c=';
    final uri = Uri.https('example.com', '/rtc/validate', {'access_token': token});
    failWith((request) => http.ClientException('could not reach ${request.url}', request.url));

    final error = await caught(() => sdkHttpGet(uri));

    expect(error.message, isNot(contains(Uri.encodeQueryComponent(token))));
    expect(error.message, isNot(contains(token)));
    expect(error.uri?.queryParameters['access_token'], '<redacted>');
  });

  test('an empty token is masked in the URL and leaves the message as it is', () async {
    final uri = Uri.parse('https://example.com/rtc/validate?access_token=&auto_subscribe=1');
    failWith((request) => http.ClientException('Failed to fetch', request.url));

    final error = await caught(() => sdkHttpGet(uri));

    expect(error.message, 'Failed to fetch');
    expect(error.uri?.queryParameters['access_token'], '<redacted>');
  });

  test('an aborted request keeps its type', () async {
    failWith((request) => http.RequestAbortedException(request.url));

    final error = await caught(() => sdkHttpGet(_validateUri));

    expect(error, isA<http.RequestAbortedException>());
    expect(error.toString(), isNot(contains(_token)));
    expect(error.uri?.queryParameters['access_token'], '<redacted>');
  });

  test('the message is masked when the error carries the URL of a redirect', () async {
    final redirect = Uri.parse('https://other.example.com/rtc/validate');
    failWith((request) => http.ClientException('could not reach ${request.url}', redirect));

    final error = await caught(() => sdkHttpGet(_validateUri));

    expect(error.message, isNot(contains(_token)));
    expect(error.uri, redirect);
  });

  test('the token of a redirect URL is masked when the request URL has none', () async {
    final uri = Uri.parse('https://example.com/rtc/validate');
    final redirect = Uri.parse('https://other.example.com/rtc/validate?access_token=$_token');
    failWith((_) => http.ClientException('could not reach $redirect', redirect));

    final error = await caught(() => sdkHttpGet(uri));

    expect(error.toString(), isNot(contains(_token)));
    expect(error.uri?.queryParameters['access_token'], '<redacted>');
  });

  test('a masked error keeps the stack trace of the failed request', () async {
    sdkHttpClientFactoryForTesting = (_) => MockClient((request) async => _failRequest(request.url));

    StackTrace? stackTrace;
    try {
      await sdkHttpGet(_validateUri);
    } on http.ClientException catch (_, st) {
      stackTrace = st;
    }

    expect(stackTrace.toString(), contains('_failRequest'));
  });

  test('an error whose URL carries no token is rethrown as it is', () async {
    final uri = Uri.parse('https://example.com/rtc/validate');
    final original = http.ClientException('Failed to fetch', uri);
    failWith((_) => original);

    final error = await caught(() => sdkHttpGet(uri));

    expect(error, same(original));
  });

  test('a successful request is returned untouched', () async {
    sdkHttpClientFactoryForTesting = (_) => MockClient((_) async => http.Response('success', 200));

    final response = await sdkHttpGet(_validateUri);

    expect(response.statusCode, 200);
    expect(response.body, 'success');
  });
}
