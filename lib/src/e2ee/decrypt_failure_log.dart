// Copyright 2024 LiveKit, Inc.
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
import 'dart:typed_data' show Uint8List;

import 'package:meta/meta.dart' show visibleForTesting;

import '../logger.dart';
import '../support/sdk_logger.dart';
import 'e2ee_manager.dart';

/// Exports the first decrypt warning per sender and key index, until a packet from that sender
/// and key decrypts or the sender leaves. Every failure still warns in the app log. One
/// peer's failures or successes do not hide another's. Failures that complete after their sender
/// left start no run: only the first of each departure is exported. The engine owns one
/// log per manager and session, and replaces it on manager replacement and cleanup, so a late
/// result of an old call lands in the old log.
class DecryptFailureLog {
  /// The most failing (sender, key index) pairs tracked. A run is never evicted: once this many
  /// are failing, one fixed notice is exported and further new pairs only warn locally, until
  /// the tracked pairs all recover or leave.
  static const maxFailing = 64;

  final _failing = <(String, int)>{};
  bool _overflowed = false;
  bool _reportedMissingManager = false;

  /// A missing manager affects the entire engine until its manager or session changes.
  void missingManager() {
    const message = 'Received encrypted packet but E2EE not set up';
    if (_reportedMissingManager) return logger.warningForApp(message);
    _reportedMissingManager = true;
    logger.warning(message);
  }

  /// At most [maxFailing] warnings for departed senders are exported per log.
  /// A sender that rejoins can still start a fresh run.
  int _lateWarnings = 0;

  /// The decrypts in flight per sender: one entry per sender, removed when its last decrypt
  /// completes or the sender leaves. A departure does not touch other senders' entries.
  final _pending = <String, _Pending>{};

  @visibleForTesting
  int get pendingSenders => _pending.length;

  /// Registers a decrypt from [participantIdentity] that is about to start. Pass the returned
  /// token to [failed] or [recovered] with its result.
  Object started(String participantIdentity) {
    final pending = _pending[participantIdentity] ??= _Pending();
    pending.count++;
    return pending;
  }

  /// Releases [token], and returns whether [participantIdentity] stayed since its decrypt started.
  /// [failed] and [recovered] release it; call this for a decrypt that ended without a result.
  bool release(Object token, String participantIdentity) {
    if (!identical(_pending[participantIdentity], token)) return false;
    if (--(token as _Pending).count == 0) _pending.remove(participantIdentity);
    return true;
  }

  /// Logs a failure of the decrypt that [started] returned [token] for.
  void failed(Object token, String participantIdentity, int keyIndex, String telemetryBody, String details) {
    final current = release(token, participantIdentity);
    final pair = (participantIdentity, keyIndex);
    if (_failing.contains(pair)) return logger.warningForApp(details);
    if (!current) {
      // The peer left during the decrypt and can since have rejoined. Its token keeps the episode
      // of decrypts that were in flight: one export for all of them, and no run.
      final episode = token as _Pending;
      if (episode.warned || _lateWarnings >= maxFailing) return logger.warningForApp(details);
      episode.warned = true;
      _lateWarnings++;
      return logger.warningWithDetails(telemetryBody, details);
    }
    if (_failing.length < maxFailing) {
      _failing.add(pair);
      return logger.warningWithDetails(telemetryBody, details);
    }
    if (_overflowed) return logger.warningForApp(details);
    _overflowed = true;
    logger.warningWithDetails(
      'Data packet decrypt failures from more than $maxFailing senders and keys',
      details,
    );
  }

  /// Ends the run of the decrypt that [started] returned [token] for, which succeeded.
  void recovered(Object token, String participantIdentity, int keyIndex) {
    if (release(token, participantIdentity) && _failing.remove((participantIdentity, keyIndex))) _rearm();
  }

  /// Forgets [participantIdentity], so a new failure is exported if it rejoins. Its decrypts in
  /// flight complete as late results, and no other sender's do.
  void forget(String participantIdentity) {
    _pending.remove(participantIdentity);
    _failing.removeWhere((k) => k.$1 == participantIdentity);
    _rearm();
  }

  void _rearm() {
    if (_failing.isEmpty) _overflowed = false;
  }
}

class _Pending {
  var count = 0;
  // Whether a failure that completed after the sender left warned.
  var warned = false;
}

class _DecryptReport {
  Object? error;
}

const _decryptReportKey = #livekitDecryptReport;

/// Called by [E2EEManager.handleEncryptedData] for a decrypt that threw. Returns whether the
/// engine's [decryptReported] call handles its export alongside the packet warning.
bool reportDecryptFailure(Object error) {
  final report = Zone.current[_decryptReportKey] as _DecryptReport?;
  report?.error = error;
  return report != null;
}

/// Runs [decrypt], a call to [E2EEManager.handleEncryptedData], and returns its result with the
/// error the SDK's manager reported for a null result. Per call, so concurrent packets do not mix.
Future<(Uint8List?, Object?)> decryptReported(Future<Uint8List?> Function() decrypt) async {
  final report = _DecryptReport();
  final data = await runZoned(decrypt, zoneValues: {_decryptReportKey: report});
  return (data, report.error);
}
