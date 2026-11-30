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

// Legacy: tells from getStats() whether a publisher finished its ICE restart, for a peer
// connection that does not report its selected candidate pair. The resume uses the pair reports
// of [Transport] wherever they come, which is every native platform and the browsers with
// RTCIceTransport.getSelectedCandidatePair. This file covers a browser without that method, and
// a report whose candidates carry no username fragment.
//
// Delete this file, and its one use in Engine.resumeConnection, once every supported platform
// reports selected candidate pairs with username fragments.

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../logger.dart';
import 'transport.dart';

/// Reads the selected candidate pair of a publisher from its stats, to tell whether the pair was
/// set up by its last ICE restart. Created before the restart offer is sent, so the pair from
/// before the restart is known.
@internal
class IceRestartStatsFallback {
  /// How often the stats are read again. They have no change event.
  static const pollInterval = Duration(milliseconds: 100);

  final Transport _publisher;

  /// Id of the selected pair before the restart offer, null when the stats named none.
  final String? _pairBefore;

  IceRestartStatsFallback._(this._publisher, this._pairBefore);

  /// Reads the pair before the restart. Null when [publisher] reports its selected pair, which
  /// is then used instead.
  static Future<IceRestartStatsFallback?> beforeRestart(Transport publisher) async {
    if (publisher.reportsSelectedPair) return null;
    final pair = await _selectedPair(publisher.pc);
    return IceRestartStatsFallback._(publisher, pair?.id);
  }

  /// Whether the stats show a selected pair of the last ICE restart.
  ///
  /// Where the stats name the username fragments of the pair's candidates, as libwebrtc and
  /// recent browsers do, they are compared as the pair reports are. Without fragments, a pair other
  /// than the one from before the restart offer has to do. A pair id is only two candidate ids,
  /// so this also passes on a pair picked for another reason. Where the stats name no selected
  /// pair at all, as in some browsers, there is nothing to check, and the applied answer and the
  /// connected state end the wait rather than making every resume a full reconnect.
  Future<bool> showsIceRestartPair() async {
    final pair = await _selectedPair(_publisher.pc);
    if (pair != null && pair.localUfrag != null) {
      final done = _publisher.isIceRestartPair(pair.localUfrag, pair.remoteUfrag);
      if (done) logger.fine('resumeConnection: the stats name a selected pair of the ICE restart');
      return done;
    }
    if (pair != null && _pairBefore != null) {
      final done = pair.id != _pairBefore;
      if (done) logger.fine('resumeConnection: the stats name a selected pair other than the one before the restart');
      return done;
    }
    if (pair == null && _pairBefore != null) return false;
    logger.warning('resumeConnection: no selected candidate pair to check, the publisher ICE restart is taken as done');
    return true;
  }

  /// The selected candidate pair in the stats, with the username fragments of its candidates
  /// where the stats have them. Null when the stats do not say.
  static Future<({String id, String? localUfrag, String? remoteUfrag})?> _selectedPair(
    rtc.RTCPeerConnection pc,
  ) async {
    try {
      final reports = await pc.getStats();
      final byId = {for (final report in reports) report.id: report};
      String? pairId;
      for (final report in reports) {
        if (report.type == 'transport' && report.values['selectedCandidatePairId'] is String) {
          pairId = report.values['selectedCandidatePairId'] as String;
          break;
        }
        // where transport stats are missing, the pair itself says whether it is selected
        if (report.type == 'candidate-pair' && report.values['selected'] == true) pairId = report.id;
      }
      if (pairId == null) return null;
      String? ufrag(Object? candidateId) {
        final value = byId[candidateId]?.values['usernameFragment'];
        return value is String && value.isNotEmpty ? value : null;
      }

      final pair = byId[pairId]?.values;
      final localUfrag = ufrag(pair?['localCandidateId']);
      return (
        id: pairId,
        localUfrag: localUfrag,
        remoteUfrag: localUfrag == null ? null : ufrag(pair?['remoteCandidateId']),
      );
    } catch (e) {
      logger.fine('could not read the selected candidate pair: $e');
    }
    return null;
  }
}
