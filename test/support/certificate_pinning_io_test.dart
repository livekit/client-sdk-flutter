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
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/src/exceptions.dart';
import 'package:livekit_client/src/options.dart';
import 'package:livekit_client/src/support/certificate_pinning.dart';
import 'package:livekit_client/src/support/http_client.dart';
import 'package:livekit_client/src/support/http_client/io.dart';
import 'package:livekit_client/src/support/websocket.dart';
import 'test_certificates.dart';

const _testServerHost = '127.0.0.1';

void main() {
  test('rejects exact pinned leaf certificates without trusted certificates', () async {
    final server = await _TlsTestServer.start();
    addTearDown(server.close);

    await expectLater(
      sdkHttpGet(
        Uri.parse('https://$_testServerHost:${server.port}/settings'),
        networkOptions: NetworkOptions(
          certificatePinning: CertificatePinningOptions(
            rules: [
              CertificatePinningRule(
                hosts: const [_testServerHost],
                pinnedLeafCertificates: [CertificateBytes.pem(_pemBytes(localhostCertificatePem))],
              ),
            ],
          ),
        ),
      ),
      throwsA(isA<io.HandshakeException>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(server.receivedBytes, isEmpty);
  });

  test('allows exact pinned leaf certificates with trusted leaf certificate stores', () async {
    final server = await _TlsTestServer.start();
    addTearDown(server.close);

    final response = await sdkHttpGet(
      Uri.parse('https://$_testServerHost:${server.port}/settings'),
      networkOptions: NetworkOptions(
        certificatePinning: CertificatePinningOptions(
          rules: [
            CertificatePinningRule(
              hosts: const [_testServerHost],
              pinnedLeafCertificates: [CertificateBytes.pem(_pemBytes(localhostCertificatePem))],
              trustedCertificates: [CertificateBytes.pem(_pemBytes(localhostCertificatePem))],
            ),
          ],
        ),
      ),
    );

    expect(response.statusCode, 200);
    expect(response.body, 'OK');
    expect(server.receivedText, contains('GET /settings HTTP/1.1'));
  });

  test('allows trusted leaf certificate stores without SPKI pins', () async {
    final server = await _TlsTestServer.start();
    addTearDown(server.close);

    final response = await sdkHttpGet(
      Uri.parse('https://$_testServerHost:${server.port}/settings'),
      networkOptions: NetworkOptions(
        certificatePinning: CertificatePinningOptions(
          rules: [
            CertificatePinningRule(
              hosts: const [_testServerHost],
              trustedCertificates: [CertificateBytes.pem(_pemBytes(localhostCertificatePem))],
            ),
          ],
        ),
      ),
    );

    expect(response.statusCode, 200);
    expect(response.body, 'OK');
    expect(server.receivedText, contains('GET /settings HTTP/1.1'));
  });

  test('allows trusted CA certificate stores without SPKI pins', () async {
    final server = await _TlsTestServer.start();
    addTearDown(server.close);

    final response = await sdkHttpGet(
      Uri.parse('https://$_testServerHost:${server.port}/settings'),
      networkOptions: NetworkOptions(
        certificatePinning: CertificatePinningOptions(
          rules: [
            CertificatePinningRule(
              hosts: const [_testServerHost],
              trustedCertificates: [CertificateBytes.pem(_pemBytes(_trustedCaCertificatePem))],
            ),
          ],
        ),
      ),
    );

    expect(response.statusCode, 200);
    expect(response.body, 'OK');
    expect(server.receivedText, contains('GET /settings HTTP/1.1'));
  });

  test('validates SPKI pins before sending HTTP request bytes', () async {
    final server = await _TlsTestServer.start();
    addTearDown(server.close);

    await expectLater(
      sdkHttpGet(
        Uri.parse('https://$_testServerHost:${server.port}/rtc'),
        headers: const {'Authorization': 'Bearer token'},
        networkOptions: NetworkOptions(
          certificatePinning: CertificatePinningOptions(
            rules: [
              CertificatePinningRule(
                hosts: const [_testServerHost],
                primaryPins: const ['sha256/not-the-presented-pin'],
                pinnedLeafCertificates: [CertificateBytes.pem(_pemBytes(localhostCertificatePem))],
                trustedCertificates: [CertificateBytes.pem(_pemBytes(localhostCertificatePem))],
              ),
            ],
          ),
        ),
      ),
      throwsA(isA<CertificatePinningException>()),
    );

    await server.waitForConnection();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(server.receivedBytes, isEmpty);
  });

  test('validates SPKI pins with trusted stores before sending HTTP request bytes', () async {
    final server = await _TlsTestServer.start();
    addTearDown(server.close);

    await expectLater(
      sdkHttpGet(
        Uri.parse('https://$_testServerHost:${server.port}/rtc'),
        headers: const {'Authorization': 'Bearer token'},
        networkOptions: NetworkOptions(
          certificatePinning: CertificatePinningOptions(
            rules: [
              CertificatePinningRule(
                hosts: const [_testServerHost],
                primaryPins: const ['sha256/not-the-presented-pin'],
                trustedCertificates: [CertificateBytes.pem(_pemBytes(_trustedCaCertificatePem))],
              ),
            ],
          ),
        ),
      ),
      throwsA(isA<CertificatePinningException>()),
    );

    await server.waitForConnection();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(server.receivedBytes, isEmpty);
  });

  test('validates SPKI pins before sending WSS request bytes', () async {
    final server = await _TlsTestServer.start();
    addTearDown(server.close);

    await expectLater(
      LiveKitWebSocket.connect(
        Uri.parse('wss://$_testServerHost:${server.port}/rtc'),
        headers: const {'Authorization': 'Bearer token'},
        networkOptions: NetworkOptions(
          certificatePinning: CertificatePinningOptions(
            rules: [
              CertificatePinningRule(
                hosts: const [_testServerHost],
                primaryPins: const ['sha256/not-the-presented-pin'],
                pinnedLeafCertificates: [CertificateBytes.pem(_pemBytes(localhostCertificatePem))],
                trustedCertificates: [CertificateBytes.pem(_pemBytes(localhostCertificatePem))],
              ),
            ],
          ),
        ),
      ),
      throwsA(isA<CertificatePinningException>()),
    );

    await server.waitForConnection();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(server.receivedBytes, isEmpty);
  });

  test('allows matching pinned leaf certificates and SPKI pins together', () async {
    final server = await _TlsTestServer.start();
    addTearDown(server.close);

    final response = await sdkHttpGet(
      Uri.parse('https://$_testServerHost:${server.port}/rtc'),
      headers: const {'Authorization': 'Bearer token'},
      networkOptions: NetworkOptions(
        certificatePinning: CertificatePinningOptions(
          rules: [
            CertificatePinningRule(
              hosts: const [_testServerHost],
              primaryPins: [certificateSpkiSha256Pin(_certificateDerFromPem(localhostCertificatePem))],
              pinnedLeafCertificates: [CertificateBytes.pem(_pemBytes(localhostCertificatePem))],
              trustedCertificates: [CertificateBytes.pem(_pemBytes(_trustedCaCertificatePem))],
            ),
          ],
        ),
      ),
    );

    expect(response.statusCode, 200);
    expect(server.receivedText, contains('authorization: Bearer token'));
  });

  test('allows matching trusted certificate stores and SPKI pins together', () async {
    final server = await _TlsTestServer.start();
    addTearDown(server.close);

    final response = await sdkHttpGet(
      Uri.parse('https://$_testServerHost:${server.port}/rtc'),
      headers: const {'Authorization': 'Bearer token'},
      networkOptions: NetworkOptions(
        certificatePinning: CertificatePinningOptions(
          rules: [
            CertificatePinningRule(
              hosts: const [_testServerHost],
              primaryPins: [certificateSpkiSha256Pin(_certificateDerFromPem(localhostCertificatePem))],
              trustedCertificates: [CertificateBytes.pem(_pemBytes(_trustedCaCertificatePem))],
            ),
          ],
        ),
      ),
    );

    expect(response.statusCode, 200);
    expect(server.receivedText, contains('authorization: Bearer token'));
  });

  test('allows HTTP proxies when no pinning rule applies to the target', () async {
    final proxy = await _PlainHttpProxyServer.start();
    addTearDown(proxy.close);

    final client = createSdkIoHttpClient(
      const NetworkOptions(
        certificatePinning: CertificatePinningOptions(
          rules: [
            CertificatePinningRule(
              hosts: ['pinned.example.com'],
              primaryPins: ['sha256/not-the-presented-pin'],
            ),
          ],
        ),
      ),
    );
    addTearDown(() => client.close(force: true));

    client.findProxy = (_) => 'PROXY $_testServerHost:${proxy.port}';

    final request = await client.getUrl(
      Uri.parse('http://127.0.0.2:${proxy.port}/settings'),
    );
    final response = await request.close();
    final body = await utf8.decodeStream(response);

    expect(response.statusCode, 200);
    expect(body, 'OK');
    expect(proxy.receivedText, contains('GET http://127.0.0.2:${proxy.port}/settings HTTP/1.1'));
  });

  test('rejects HTTP proxies when TLS pinning applies to the target', () async {
    final proxy = await _PlainHttpProxyServer.start();
    addTearDown(proxy.close);

    final client = createSdkIoHttpClient(
      const NetworkOptions(
        certificatePinning: CertificatePinningOptions(
          rules: [
            CertificatePinningRule(
              hosts: [_testServerHost],
              primaryPins: ['sha256/not-the-presented-pin'],
            ),
          ],
        ),
      ),
    );
    addTearDown(() => client.close(force: true));

    client.findProxy = (_) => 'PROXY $_testServerHost:${proxy.port}';

    await expectLater(
      () async {
        final request = await client.getUrl(Uri.parse('https://$_testServerHost/settings'));
        await request.close();
      }(),
      throwsA(isA<UnsupportedError>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(proxy.receivedBytes, isEmpty);
  });
}

class _PlainHttpProxyServer {
  final io.ServerSocket _server;
  final _receivedBytes = <int>[];
  final _sockets = <io.Socket>[];
  late final StreamSubscription<io.Socket> _subscription;

  _PlainHttpProxyServer._(this._server) {
    _subscription = _server.listen(_handleSocket);
  }

  int get port => _server.port;

  List<int> get receivedBytes => List.unmodifiable(_receivedBytes);

  String get receivedText => ascii.decode(_receivedBytes, allowInvalid: true);

  static Future<_PlainHttpProxyServer> start() async {
    final server = await io.ServerSocket.bind(
      io.InternetAddress.loopbackIPv4,
      0,
    );
    return _PlainHttpProxyServer._(server);
  }

  Future<void> close() async {
    await _subscription.cancel();
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _server.close();
  }

  void _handleSocket(io.Socket socket) {
    _sockets.add(socket);
    socket.listen((data) {
      _receivedBytes.addAll(data);
      if (receivedText.contains('\r\n\r\n')) {
        socket.add(ascii.encode('HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK'));
        unawaited(socket.flush().then((_) => socket.close()));
      }
    });
  }
}

class _TlsTestServer {
  final io.SecureServerSocket _server;
  final _connected = Completer<void>();
  final _receivedBytes = <int>[];
  final _sockets = <io.SecureSocket>[];
  late final StreamSubscription<io.SecureSocket> _subscription;

  _TlsTestServer._(this._server) {
    _subscription = _server.listen(_handleSocket, onError: (_) {});
  }

  int get port => _server.port;

  List<int> get receivedBytes => List.unmodifiable(_receivedBytes);

  String get receivedText => ascii.decode(_receivedBytes, allowInvalid: true);

  static Future<_TlsTestServer> start() async {
    final context = io.SecurityContext()
      ..useCertificateChainBytes(_pemBytes(localhostCertificatePem))
      ..usePrivateKeyBytes(_pemBytes(localhostPrivateKeyPem));
    final server = await io.SecureServerSocket.bind(
      io.InternetAddress.loopbackIPv4,
      0,
      context,
    );
    return _TlsTestServer._(server);
  }

  Future<void> waitForConnection() async {
    if (_connected.isCompleted) {
      return;
    }
    await _connected.future.timeout(const Duration(seconds: 1), onTimeout: () {});
  }

  Future<void> close() async {
    await _subscription.cancel();
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _server.close();
  }

  void _handleSocket(io.SecureSocket socket) {
    _sockets.add(socket);
    if (!_connected.isCompleted) {
      _connected.complete();
    }

    socket.listen((data) {
      _receivedBytes.addAll(data);
      if (receivedText.contains('\r\n\r\n')) {
        socket.add(ascii.encode('HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK'));
        unawaited(socket.flush().then((_) => socket.close()));
      }
    });
  }
}

List<int> _pemBytes(String pem) => ascii.encode(pem);

List<int> _certificateDerFromPem(String pem) {
  final base64Body = pem.split('\n').where((line) => line.isNotEmpty && !line.startsWith('-----')).join();
  return base64Decode(base64Body);
}

const _trustedCaCertificatePem = '''
-----BEGIN CERTIFICATE-----
MIIDojCCAoqgAwIBAgIUXrZwbSCNTAZ2+2lUbPTSb9dYaJIwDQYJKoZIhvcNAQEL
BQAwVzELMAkGA1UEBhMCVVMxCzAJBgNVBAgMAkNBMRAwDgYDVQQKDAdMaXZlS2l0
MQ0wCwYDVQQLDARUZXN0MRowGAYDVQQDDBFMaXZlS2l0IFRlc3QgQ0EgNjAeFw0y
NjA1MDUwMjA0MjdaFw0yNzA1MDUwMjA0MjdaMFcxCzAJBgNVBAYTAlVTMQswCQYD
VQQIDAJDQTEQMA4GA1UECgwHTGl2ZUtpdDENMAsGA1UECwwEVGVzdDEaMBgGA1UE
AwwRTGl2ZUtpdCBUZXN0IENBIDYwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEK
AoIBAQDLS6cQd3FuzOj88FQqIlXndmjhgXhGDiCipj1jEZ4MgVR3cbm+FfwEL2KC
TOLTJpBmMGL5DyRGHFZjD/+h3IxRGeO2nlAn8o2lVoXvCWfJfZMkZN9660oWGQDr
+HM3TmoQqAkwBnTynv3embsgOGhhtBQ9FADa1x4KeNU4NRUQQbCDDuU1wPcS+3Rd
/LgJOtfMG+tD6ACEaYV/SskHxASxEVPL4kpxzgNSGju4Hyo/v1bA9jvMCgFcp951
YQ9nkVreNpbIQ3N8exfTVFPrh0aWtg7RM52SQ1bVZP0/y3yMV4UqJwus0wzNNza4
89PBnZ4yVqr13zNGWRzXXJx4hNjtAgMBAAGjZjBkMBIGA1UdEwEB/wQIMAYBAf8C
AQEwDgYDVR0PAQH/BAQDAgGGMB0GA1UdDgQWBBSD7seTcG6sMU5MYiZJH1hXZzMD
vjAfBgNVHSMEGDAWgBSD7seTcG6sMU5MYiZJH1hXZzMDvjANBgkqhkiG9w0BAQsF
AAOCAQEAfM6fhcnDnNAenSkX2Bj4y0G3gYD5yvJykmE5uBbLB1sCteott1bqCAI0
rWwWthtrMqOgIy+E3AWRD5Dbh/RutrCKvM+bwWI6nuOTxKyD0Eg4Q7LJci6kBaZP
uHfu4D+4hQUbPVZu9MEzd4h7VV21goLs/Toj772NY5gsgNGT1ZEaSdalvtm2Aprq
Bht1zaNWX64rpTVlj4EInRMtXXoJym+KWx9UGzXSuEffCko3Bjyj7XxDpLHjCe3t
xHbBuvt8/X9G6LmM2XHenHs3R8fE+MR+q+J7+ydc5iYe/TF5so2l5k6OPMDASdaw
tx3DB1buXwYfqvJMfxUHHDcBB9fh1Q==
-----END CERTIFICATE-----
''';
