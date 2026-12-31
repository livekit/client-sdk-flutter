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
import 'dart:math' as math;

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';
import 'package:sdp_transform/sdp_transform.dart' as sdp_transform;
import 'package:synchronized/synchronized.dart' as sync;

import '../exceptions.dart';
import '../extensions.dart';
import '../internal/types.dart';
import '../logger.dart';
import '../options.dart';
import '../support/disposable.dart';
import '../support/platform.dart';
import '../support/reusable_completer.dart';
import '../types/other.dart';
import '../utils.dart';

const ddExtensionURI = 'https://aomediacodec.github.io/av1-rtp-spec/#dependency-descriptor-rtp-header-extension';

/*
 * Video codecs use a very low bitrate at the beginning and increase slowly by
 * the bandwidth estimator until they reach the target bitrate. The process commonly
 * costs more than 10 seconds causing subscribers to get blurry video at the first
 * few seconds. We use x-google-start-bitrate to hint the BWE to start higher.
 *
 * Why 90%: Gives ~10% headroom for bandwidth estimation while starting close to target.
 * Why same for all codecs: Target bitrate already accounts for codec efficiency
 * (e.g., users set lower targets for VP9/AV1 knowing they're more efficient).
 * Why cap at 1 Mbps: Prevents BWE from starting too aggressively on high bitrate tracks.
 */
const startBitrateMultiplier = 0.9;

/// Maximum x-google-start-bitrate in kbps. 1 Mbps prevents BWE from starting too aggressively.
const maxStartBitrateKbps = 1000;

/// Minimum x-google-start-bitrate in kbps: libwebrtc's own default starting estimate. A target
/// below this gets no hint, since seeding above the real capacity costs more than the ramp it
/// saves, and a slow connection is seeded no higher than this.
const minTargetBitrateKbps = 300;

/// Connection setup times bounding the ramp in [computeTrackStartBitrate]: at or below the first
/// the hint is capped at [maxStartBitrateKbps], at or above the second at [minTargetBitrateKbps].
/// Measured on shaped links (CLT-3380): healthy links set up in under 860 ms, a 1 Mbps link with
/// 150 ms RTT took 1.1–1.7 s, a 500 kbps link ~2.3 s at the median, and a 300 kbps link never
/// under 3 s. The first sits above the 1 Mbps link, which a lower seed only slows down, and the
/// second above the 500 kbps link's median, so only links that cannot carry more land at the floor.
const setupTimeForMaxStartBitrate = Duration(milliseconds: 1500);
const setupTimeForMinStartBitrate = Duration(milliseconds: 3500);

@internal
class TrackBitrateInfo {
  String? cid;
  rtc.RTCRtpTransceiver? transceiver;
  String codec;
  int maxbr;
  bool isScreenShare;
  TrackBitrateInfo({
    required this.cid,
    required this.transceiver,
    required this.codec,
    required this.maxbr,
    this.isScreenShare = false,
  });
}

/// Codec payload for [codec] in this media section, when the section carries [cid].
///
/// Returns `null` when the section does not belong to the track, `0` when it does but does
/// not offer the requested codec, and the codec payload otherwise.
@internal
int? findTrackCodecPayload(Map<String, dynamic> media, String cid, String codec) {
  final msid = media['msid'];
  if (msid is! String || !msid.contains(cid)) {
    return null;
  }
  for (final rtp in (media['rtp'] as List? ?? const [])) {
    if ((rtp['codec'] as String?)?.toUpperCase() == codec.toUpperCase()) {
      return rtp['payload'] as int;
    }
  }
  return 0;
}

/// Cap on the start bitrate for a connection that took [connectionSetupTime] to set up.
///
/// Connection setup time (signaling join plus ICE/DTLS) is the only network signal there is
/// before the first video offer, since libwebrtc cannot probe the path until a video sender
/// exists. It grows with round-trip time and loss, which also mark the links where a 1 Mbps
/// seed overshoots, so the cap ramps linearly from [maxStartBitrateKbps] at
/// [setupTimeForMaxStartBitrate] down to [minTargetBitrateKbps] at [setupTimeForMinStartBitrate].
/// Without a setup time the cap stays at the 1 Mbps ceiling.
@internal
int computeStartBitrateCap(Duration? connectionSetupTime) {
  if (connectionSetupTime == null) {
    return maxStartBitrateKbps;
  }
  final fast = setupTimeForMaxStartBitrate.inMilliseconds;
  final slow = setupTimeForMinStartBitrate.inMilliseconds;
  final ramp = ((connectionSetupTime.inMilliseconds - fast) / (slow - fast)).clamp(0.0, 1.0);
  return (maxStartBitrateKbps - ramp * (maxStartBitrateKbps - minTargetBitrateKbps)).round();
}

/// Start bitrate hinted for a single track, or `null` when its target is too low to be
/// worth seeding.
///
/// 90% of the target leaves ~10% headroom for the estimator to settle. The same multiplier
/// is used for every codec because the target already reflects the codec's efficiency.
/// Camera is capped at 1 Mbps, lowered for a slow [connectionSetupTime] (see
/// [computeStartBitrateCap]), so the estimator does not open too aggressively. Screen share is
/// exempt from both caps, because its content needs the bitrate immediately to stay legible.
@internal
int? computeTrackStartBitrate(TrackBitrateInfo trackbr, [Duration? connectionSetupTime]) {
  if (trackbr.maxbr < minTargetBitrateKbps) {
    return null;
  }
  final calculated = (trackbr.maxbr * startBitrateMultiplier).round();
  return trackbr.isScreenShare ? calculated : math.min(calculated, computeStartBitrateCap(connectionSetupTime));
}

/// The single start bitrate for this peer connection: the largest hint among the video
/// m-sections of [media] that map to a published track.
///
/// libwebrtc reads `x-google-start-bitrate` per m-section but applies it to the shared
/// `Call` (`WebRtcVideoSendChannel::ApplyChangedParams` -> `SetSdpBitrateParameters`), where
/// `RtpBitrateConfigurator` holds one config for the whole connection. Differing per-section
/// values are therefore last-writer-wins, decided by m-section order, so every video section
/// gets the same number instead.
///
/// Only sections that can send local media are considered. [trackBitrates] is append-only and
/// an unpublished section keeps its `a=msid`, so matching on msid alone would still pair a
/// stale entry with its old section — letting an uncapped screen-share target seed a
/// connection that now carries only a camera, or consuming the one-shot hint on a section that
/// sends nothing. `recvonly` and `inactive` are the only directions that cannot carry local
/// media, and they are exactly where a section lands once its sender is removed (`removeTrack`
/// moves sendonly to inactive and sendrecv to recvonly); everything else sends, including a
/// section with no direction attribute, which SDP defaults to `sendrecv`.
@internal
int? computeConnectionStartBitrate(
  List<dynamic> media,
  List<TrackBitrateInfo> trackBitrates, [
  Duration? connectionSetupTime,
]) {
  int? connectionStartBitrate;
  for (final m in media) {
    final direction = m['direction'];
    if (m['type'] != 'video' || direction == 'recvonly' || direction == 'inactive') {
      continue;
    }
    for (final trackbr in trackBitrates) {
      final cid = trackbr.cid;
      if (cid == null) {
        continue;
      }
      final codecPayload = findTrackCodecPayload(m, cid, trackbr.codec);
      if (codecPayload == null) {
        continue;
      }
      final startBitrate = codecPayload > 0 ? computeTrackStartBitrate(trackbr, connectionSetupTime) : null;
      if (startBitrate != null && (connectionStartBitrate == null || startBitrate > connectionStartBitrate)) {
        connectionStartBitrate = startBitrate;
      }
      break;
    }
  }
  return connectionStartBitrate;
}

/// Declares `x-google-start-bitrate` on [codecPayload]'s fmtp. This SDP munging is used for a
/// bitrate setting that cannot be applied through the sender's encodings.
///
/// The section always carries the hint afterwards: either its existing fmtp line gains the
/// parameter, or one is created for the payload.
@internal
void applyVideoStartBitrate(Map<String, dynamic> media, int codecPayload, int startBitrate) {
  final fmtpList = (media['fmtp'] as List? ?? const []);
  for (final fmtp in fmtpList) {
    if (fmtp['payload'] == codecPayload) {
      // A payload type is shared across the bundle, so a value written for one section is
      // already the connection-level one; leave it rather than rewrite it.
      if (!(fmtp['config'] as String).contains('x-google-start-bitrate')) {
        fmtp['config'] += ';x-google-start-bitrate=$startBitrate';
      }
      return;
    }
  }
  // VP8 and some codecs may not have an existing fmtp line.
  fmtpList.add(<String, dynamic>{
    'payload': codecPayload,
    'config': 'x-google-start-bitrate=$startBitrate',
  });
  media['fmtp'] = fmtpList;
}

/// Adds plain NACK to every Opus payload in an audio media section.
///
/// The SFU negotiates audio feedback from the first audio section, so single-PC
/// send-only sections must advertise it before subscriptions exist. Existing plain
/// or wildcard NACK is preserved; `nack pli` does not imply plain NACK.
@internal
void ensureOpusNack(Map<String, dynamic> media) {
  if (media['type'] != 'audio') return;
  final opusPayloads = (media['rtp'] as List? ?? const [])
      .where((rtp) => (rtp['codec'] as String?)?.toLowerCase() == 'opus')
      .map((rtp) => rtp['payload'] as int)
      .toSet();
  if (opusPayloads.isEmpty) return;

  final feedback = media['rtcpFb'] as List? ?? <dynamic>[];
  for (final payload in opusPayloads) {
    final hasNack = feedback.any(
      (fb) =>
          (fb['payload'] == payload || fb['payload'] == '*') &&
          fb['type'] == 'nack' &&
          (fb['subtype'] == null || fb['subtype'] == ''),
    );
    if (!hasNack) {
      feedback.add({'payload': payload, 'type': 'nack'});
    }
  }
  media['rtcpFb'] = feedback;
}

/// Accepts Opus NACK only on answer sections whose MID offered it.
@internal
String mungeOpusNackForAnswer(String answer, String offer) {
  final offeredMedia = sdp_transform.parse(offer)['media'] as List? ?? const [];
  final nackMids = <String>{};
  for (final media in offeredMedia) {
    if (media['type'] != 'audio' || media['mid'] == null) continue;
    final opus = (media['rtp'] as List? ?? const [])
        .where((rtp) => (rtp['codec'] as String?)?.toLowerCase() == 'opus')
        .map((rtp) => rtp['payload'])
        .toSet();
    final feedback = media['rtcpFb'] as List? ?? const [];
    if (opus.isNotEmpty &&
        feedback.any(
          (fb) =>
              (fb['payload'] == '*' || opus.contains(fb['payload'])) &&
              fb['type'] == 'nack' &&
              (fb['subtype'] == null || fb['subtype'] == ''),
        )) {
      nackMids.add(media['mid'].toString());
    }
  }
  if (nackMids.isEmpty) return answer;
  final document = sdp_transform.parse(answer);
  var changed = false;
  for (final media in document['media'] as List? ?? const []) {
    if (media['mid'] == null || !nackMids.contains(media['mid'].toString())) continue;
    final before = (media['rtcpFb'] as List? ?? const []).length;
    ensureOpusNack(media);
    changed = changed || (media['rtcpFb'] as List? ?? const []).length != before;
  }
  return changed ? sdp_transform.write(document, null) : answer;
}

/// The transceiver mid of each track in [midReaders] (track cid -> a function reading the mid of
/// the transceiver that sends it), for the `midByCid` argument of
/// [mungeAudioFrameDurationForAnswer].
///
/// A read that throws, returns null or returns '' is skipped, so that track falls back to the
/// msid match. On web `mid` throws while a transceiver has none yet (for example one added after
/// the current offer); a native transceiver is a snapshot and keeps '' for good.
@internal
Map<String, String> readAudioFrameMids(Map<String, String? Function()> midReaders) {
  final midByCid = <String, String>{};
  for (final entry in midReaders.entries) {
    try {
      final mid = entry.value();
      if (mid != null && mid.isNotEmpty) midByCid[entry.key] = mid;
    } catch (_) {
      // no mid yet
    }
  }
  return midByCid;
}

/// The mid of each audio section of [offer] that carries a track id in its `a=msid`, by that id.
/// libwebrtc writes the id of the sender there, which is the track id unless a live sender
/// already has it.
@internal
Map<String, String> midsByMsidTrackId(String offer) {
  final midByTrackId = <String, String>{};
  for (final media in sdp_transform.parse(offer)['media'] as List? ?? const []) {
    final msid = media['msid'];
    final mid = media['mid'];
    if (media['type'] != 'audio' || msid is! String || mid == null) continue;
    final tokens = msid.trim().split(RegExp(r'\s+'));
    if (tokens.length >= 2) midByTrackId.putIfAbsent(tokens[1], () => '$mid');
  }
  return midByTrackId;
}

/// The current mid of the transceiver whose sender has [senderId] among [transceivers], or null
/// when there is none or it has no mid yet. Native transceivers are snapshots, so the one returned
/// by `addTransceiver` keeps an empty mid; a fresh list from getTransceivers has the assigned one.
@internal
String? midOfSender(Iterable<rtc.RTCRtpTransceiver> transceivers, String senderId) {
  for (final transceiver in transceivers) {
    if (transceiver.sender.senderId != senderId) continue;
    final mid = transceiver.mid;
    return mid.isEmpty ? null : mid;
  }
  return null;
}

/// Writes `a=ptime` into the audio sections of the [answer] that carry one of our tracks, and
/// returns the answer unchanged when nothing applies.
///
/// libwebrtc builds the send codec from the remote description, and the Opus encoder takes its
/// frame length from that codec's `ptime`, which the SDP parser fills from the section's
/// `a=ptime` line. So the value has to be on the answer we apply, not on our own offer. An
/// answer to a send-only section carries no `a=msid`, so sections are matched to tracks
/// through the `mid` of our [offer], whose section does carry the track's msid. Only the
/// sections of the given tracks change.
///
/// [frameDurationMsByCid] maps a track cid to the frame length wanted for it. [midByCid] maps a
/// track cid to the mid of the transceiver sending it, and is tried first: the track id in
/// `a=msid` need not be the MediaStreamTrack id (Firefox writes its own), so the msid match can
/// miss. A track without an entry falls back to the msid match.
@internal
String mungeAudioFrameDurationForAnswer(
  String answer,
  String offer,
  Map<String, int> frameDurationMsByCid, {
  Map<String, String> midByCid = const {},
}) {
  if (frameDurationMsByCid.isEmpty) return answer;
  final frameDurationMsByMid = <String, int>{
    for (final entry in frameDurationMsByCid.entries)
      if (midByCid[entry.key] != null) midByCid[entry.key]!: entry.value,
  };
  for (final media in sdp_transform.parse(offer)['media'] as List? ?? const []) {
    final msid = media['msid'];
    final mid = media['mid'];
    if (media['type'] != 'audio' || msid is! String || mid == null) continue;
    if (frameDurationMsByMid.containsKey('$mid')) continue;
    // `a=msid:<stream id> <track id>`: compare the track id exactly
    final tokens = msid.trim().split(RegExp(r'\s+'));
    if (tokens.length < 2) continue;
    // a track whose sender mid is known was placed above; never match it again by msid
    final frameDurationMs = midByCid.containsKey(tokens[1]) ? null : frameDurationMsByCid[tokens[1]];
    if (frameDurationMs != null) frameDurationMsByMid['$mid'] = frameDurationMs;
  }
  if (frameDurationMsByMid.isEmpty) return answer;

  final document = sdp_transform.parse(answer);
  var changed = false;
  for (final media in document['media'] as List? ?? const []) {
    final frameDurationMs = frameDurationMsByMid['${media['mid']}'];
    // an inactive section carries no track any more, even if its mid is still registered
    if (media['type'] != 'audio' || media['direction'] == 'inactive') continue;
    if (frameDurationMs == null || media['ptime'] == frameDurationMs) continue;
    media['ptime'] = frameDurationMs;
    changed = true;
  }
  return changed ? sdp_transform.write(document, null) : answer;
}

/// Called with each new offer and its id. Internal, the engine sends both to the server.
@internal
typedef TransportOnOffer = void Function(rtc.RTCSessionDescription offer, int offerId);
typedef TransportOnNegotiationError = void Function(Object error);
typedef PeerConnectionCreate =
    Future<rtc.RTCPeerConnection> Function(Map<String, dynamic> configuration, [Map<String, dynamic> constraints]);

/// a wrapper around PeerConnection
@internal
class Transport extends Disposable {
  final rtc.RTCPeerConnection pc;
  final List<rtc.RTCIceCandidate> _pendingCandidates = [];
  final List<TrackBitrateInfo> _bitrateTrackers = [];

  /// Audio frame length wanted per track cid, written into each answer (see
  /// [mungeAudioFrameDurationForAnswer]).
  final Map<String, int> _audioFrameDurations = {};

  /// The transceiver sending each track in [_audioFrameDurations], whose mid is read when an
  /// answer arrives. It is kept per transceiver rather than per sender track, so a track replaced
  /// by `restartTrack` is still found: its transceiver and mid stay the same. Reading
  /// `sender.track` is avoided because on web every read creates a new track wrapper with
  /// listeners that are never removed.
  final Map<String, rtc.RTCRtpTransceiver> _audioFrameTransceivers = {};

  /// Whether an offer carrying the connection-level `x-google-start-bitrate` has been
  /// accepted locally. The hint is written once per peer connection: libwebrtc retains
  /// `start_bitrate_bps` in `RtpBitrateConfigurator` and re-applies it on network route
  /// changes, so a later rewrite is at best a no-op and at worst restarts a converged
  /// bandwidth estimator. A new peer connection (full reconnect) seeds a new estimator.
  bool _hasAppliedVideoStartBitrate = false;

  /// Times the connection attempt that created this transport, from the top of
  /// `Engine.connect` until the primary transport connects, when the engine stops it.
  /// [computeTrackStartBitrate] lowers the hint for slow connections. A full reconnect builds
  /// a new transport and times itself again; a resume keeps this one and its estimator.
  Stopwatch? _connectStopwatch;

  bool restartingIce = false;
  bool renegotiate = false;

  /// Id the dependency descriptor extension was mapped to in the last offer, 0
  /// before one was chosen. See [ensureVideoDDExtension].
  int _ddExtID = 0;

  /// Also negotiate the dependency descriptor on receive-only video sections. Set
  /// in single PC mode, where subscribed video arrives on this transport's
  /// recvonly sections, so SVC layers can be told apart on receive.
  @internal
  bool negotiateReceivedVideoDependencyDescriptor = false;

  /// Advertise Opus NACK on local audio offers when this peer connection also receives.
  /// Set from the effective single-PC mode, which can differ from the requested mode after fallback.
  @internal
  bool negotiateOpusNack = false;

  /// Id of the last offer created. Ids start at 1, so 0 stays free for an answer from a
  /// server that does not echo offer ids.
  int _latestOfferId = 0;

  /// Id of the last offer created on this transport, 0 before the first one.
  @internal
  int get latestOfferId => _latestOfferId;

  /// Id of the last offer whose answer was applied.
  int _answeredOfferId = 0;

  /// Id (0 if unnumbered) of the answer being applied right now, so a copy that arrives
  /// mid-apply is recognised as a duplicate too.
  int? _answerInFlight;

  /// Id of the offer the local description holds, the offer an answer without an id answers.
  int _localOfferId = 0;

  /// Id of the last ICE restart offer sent, 0 before the first one.
  int _iceRestartOfferId = 0;

  /// An answer to the last ICE restart offer, or to an offer after it, has been applied.
  bool _iceRestartAnswered = false;

  /// Local ICE username fragment of the last ICE restart offer.
  String? _iceRestartLocalUfrag;

  /// Remote ICE username fragment of the latest answer applied since the last ICE restart offer.
  String? _iceRestartRemoteUfrag;

  /// Whether the peer connection reports changes of its selected candidate pair with the ICE
  /// username fragments of its candidates. Set by the first such report, which comes when the
  /// connection first selects a pair.
  bool _reportsSelectedPair = false;

  /// Username fragments of the selected candidate pair from the latest report.
  ({String? local, String? remote})? _selectedPair;

  rtc.RTCPeerConnectionState? _reportedConnectionState;

  /// Completed whenever [iceRestartAnswered], [reportedConnectionState] or the reported selected
  /// candidate pair changes, and on dispose.
  final ReusableCompleter<void> _iceRestartChanged = ReusableCompleter<void>();

  /// Builds one offer at a time. A call that overlaps another waits for it, then finds that
  /// offer waiting for its answer and defers to [renegotiate] instead of sending a second one.
  /// Only an ICE restart replaces a waiting offer.
  final _offerLock = sync.Lock();
  @internal
  TransportOnOffer? onOffer;
  TransportOnNegotiationError? onNegotiationError;
  Function? _cancelDebounce;
  ConnectOptions connectOptions;

  // private constructor
  Transport._(this.pc, this.connectOptions) {
    _listenForSelectedCandidatePair();
    //
    onDispose(() async {
      // wake a wait for the ICE restart, it sees the transport disposed
      _iceRestartChanged.complete();
      _cancelDebounce?.call();
      _cancelDebounce = null;

      // Ensure callbacks won't fire any more
      pc.onRenegotiationNeeded = null;
      pc.onIceCandidate = null;
      pc.onConnectionState = null;
      pc.onIceConnectionState = null;
      pc.onTrack = null;
      pc.onSelectedCandidatePairChanged = null;

      // Remove all senders
      List<rtc.RTCRtpSender> senders = [];
      try {
        senders = await pc.getSenders();
      } catch (err) {
        logger.warning('getSenders() failed with error: $err');
      }

      for (final e in senders) {
        try {
          await pc.removeTrack(e);
        } catch (err) {
          logger.warning('removeTrack() failed with error: $err');
        }
      }

      await pc.close();
      await pc.dispose();
    });
  }

  static Future<Transport> create(
    PeerConnectionCreate peerConnectionCreate, {
    RTCConfiguration? rtcConfig,
    required ConnectOptions connectOptions,
  }) async {
    rtcConfig ??= const RTCConfiguration();
    logger.fine('[PCTransport] creating ${rtcConfig.toMap()}');
    final pc = await peerConnectionCreate(rtcConfig.toMap());
    return Transport._(pc, connectOptions);
  }

  void setConnectStopwatch(Stopwatch stopwatch) {
    _connectStopwatch = stopwatch;
  }

  /// The setup time the start bitrate hint is derived from: the completed setup time once the
  /// engine has stopped the stopwatch, or, for a video offer created before then (an app that
  /// publishes as soon as the join completes), the time elapsed so far. That is a lower bound
  /// on the eventual setup time, so it can only err toward the 1 Mbps ceiling.
  @internal
  Duration? get connectionSetupTimeForOffer => _connectStopwatch?.elapsed;

  late final negotiate = Utils.createDebounceFunc(
    (void _) => _createAndSendOfferReportingErrors(),
    cancelFunc: (f) => _cancelDebounce = f,
    wait: connectOptions.timeouts.debounce,
  );

  /// The debouncer and the offer deferred until the answer arrives have no caller that handles
  /// errors, so a failure here would surface as an unhandled error. Hand it to
  /// [onNegotiationError] instead. Direct [createAndSendOffer] callers still get the error.
  Future<void> _createAndSendOfferReportingErrors() async {
    try {
      await createAndSendOffer();
    } catch (error) {
      logger.warning('[$objectId] negotiate() failed with error: $error');
      onNegotiationError?.call(error);
    }
  }

  /// Whether an answer for [offerId] answers an offer older than the latest one
  /// sent. Unnumbered answers (0, from servers that do not echo the id) never are.
  @internal
  bool isStaleAnswer(int offerId) => _latestOfferId > 0 && offerId > 0 && offerId != _latestOfferId;

  /// [offerId] is the id of the offer an answer answers, or the server's id for a remote
  /// offer. 0 from servers that send none.
  Future<void> setRemoteDescription(rtc.RTCSessionDescription sd, {int offerId = 0}) async {
    if (isDisposed) {
      logger.warning('[$objectId] setRemoteDescription() already disposed');
      return;
    }

    if (sd.type == 'answer') {
      if (isStaleAnswer(offerId)) {
        logger.warning('[$objectId] ignoring answer for old offer $offerId, latest is $_latestOfferId');
        return;
      }
      if (_answerInFlight == offerId) {
        logger.warning('[$objectId] ignoring duplicate answer (offerId: $offerId)');
        return;
      }
      // claimed before any await, so a copy arriving mid-apply is caught too
      _answerInFlight = offerId;
    }

    try {
      if (sd.type == 'answer' && await _isAnswered(offerId)) {
        logger.warning('[$objectId] ignoring duplicate answer (offerId: $offerId)');
        return;
      }
      String? munged;
      if (sd.type == 'answer' && _audioFrameDurations.isNotEmpty) {
        try {
          final offer = (await pc.getLocalDescription())?.sdp;
          if (offer != null) {
            final answer = sd.sdp ?? '';
            final midByCid = await _audioFrameMids(offer);
            final result = mungeAudioFrameDurationForAnswer(
              answer,
              offer,
              _audioFrameDurations,
              midByCid: midByCid,
            );
            if (result != answer) munged = result;
          }
        } catch (e) {
          logger.warning('[$objectId] not able to set the audio frame duration, applying the answer as is: $e');
        }
      }
      if (munged == null) {
        await pc.setRemoteDescription(sd);
      } else {
        await setMungedSDP(sd: sd, munged: munged, remote: true);
      }
      // only a successfully applied answer makes later copies duplicates
      if (sd.type == 'answer' && offerId > 0) _answeredOfferId = offerId;
      // An answer to the restart offer, or to a later offer that carries the same new ICE
      // credentials, gives the connection what it needs to finish the restart.
      final answers = offerId > 0 ? offerId : _localOfferId;
      if (sd.type == 'answer' && _iceRestartOfferId > 0 && answers >= _iceRestartOfferId) {
        // the latest answer names the remote credentials the restarted connection uses
        _iceRestartRemoteUfrag = iceUfragOf(sd.sdp);
        _iceRestartAnswered = true;
        _iceRestartChanged.complete();
      }
    } catch (e) {
      logger.warning('[$objectId] setRemoteDescription() failed with error: $e');
    } finally {
      // released however the apply ends, so a genuine retry is still possible
      if (sd.type == 'answer') _answerInFlight = null;
    }

    for (final candidate in _pendingCandidates) {
      await pc.addCandidate(candidate);
    }

    _pendingCandidates.clear();
    restartingIce = false;

    if (renegotiate) {
      renegotiate = false;
      // The signal listener that awaits this call has no reconnect handling, so a failed deferred
      // offer is reported to [onNegotiationError] like a debounced one. Without a handler the
      // error propagates to the caller instead of being dropped.
      if (onNegotiationError == null) {
        await createAndSendOffer();
      } else {
        await _createAndSendOfferReportingErrors();
      }
    }
  }

  /// Whether the offer [offerId] answers already has its answer applied. Servers that do not
  /// echo offer ids leave only the signaling state to go by: in `stable` there is no local
  /// offer left to answer.
  Future<bool> _isAnswered(int offerId) async {
    if (offerId > 0) return offerId == _answeredOfferId;
    return await pc.getSignalingState() == rtc.RTCSignalingState.RTCSignalingStateStable;
  }

  Future<void> createAndSendOffer([RTCOfferOptions? options]) =>
      _offerLock.synchronized(() => _createAndSendOffer(options));

  Future<void> _createAndSendOffer(RTCOfferOptions? options) async {
    if (isDisposed) {
      logger.warning('[$objectId] createAndSendOffer() already disposed');
      return;
    }

    if (onOffer == null) {
      logger.warning('onOffer is null');
      return;
    }

    if (options?.iceRestart ?? false) {
      logger.fine('restarting ICE');
      restartingIce = true;
    }

    if (await pc.getSignalingState() == rtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
      // we're waiting for the peer to accept our offer, so we'll just wait
      // the only exception to this is when ICE restart is needed
      if (!(options?.iceRestart ?? false)) {
        // Nothing may be awaited between reading the state and setting the flag. The answer
        // can finish applying in that gap, and setRemoteDescription checks the flag only once,
        // so a flag set after that check is never picked up and this offer is never sent.
        renegotiate = true;
        return;
      }
      final currentSD = await getRemoteDescription();
      if (currentSD == null) {
        // TODO: handle when ICE restart is needed but we don't have a remote description
        // the best thing to do is to recreate the peerconnection
        renegotiate = true;
        return;
      }
      try {
        await pc.setRemoteDescription(currentSD);
      } catch (e) {
        // The pending offer added media sections the last answer does not have (a
        // track published, or a receive section the server asked for, in single PC
        // mode), so the answer is rejected and the offer stays pending. Retrying
        // would fail the same way: report it as a media failure so the next
        // reconnect attempt rebuilds the peer connection.
        throw MediaConnectException('ICE restart could not re-apply the last answer: $e');
      }
    }

    if (restartingIce && !lkPlatformIs(PlatformType.web)) {
      await pc.restartIce();
    }

    // actually negotiate
    final offerId = ++_latestOfferId;
    logger.fine('starting to negotiate (offerId: $offerId)');
    final offer = await pc.createOffer(options?.toMap() ?? <String, dynamic>{});

    if ((offer.sdp ?? '').contains('goog-sped-v1')) {
      logger.fine('negotiate with sped (WARP)');
    }

    final sdpParsed = sdp_transform.parse(offer.sdp ?? '');
    // One value for every video m-section, written only on the first offer that carries local
    // video: the hint is connection-level in libwebrtc, so differing per-section values would
    // be last-writer-wins on m-section order. Offers before any video is published (data
    // channel or audio only) find no target and leave the latch unset.
    final setupCompleted = !(_connectStopwatch?.isRunning ?? false);
    final connectionSetupTime = connectionSetupTimeForOffer;
    final connectionStartBitrate = _hasAppliedVideoStartBitrate
        ? null
        : computeConnectionStartBitrate(sdpParsed['media'] ?? const [], _bitrateTrackers, connectionSetupTime);
    if (connectionStartBitrate != null) {
      logger.info(
        'Applying x-google-start-bitrate=$connectionStartBitrate kbps '
        '(connection setup ${connectionSetupTime?.inMilliseconds} ms${setupCompleted ? '' : ', still connecting'})',
      );
    }
    var appliedVideoStartBitrate = false;
    sdpParsed['media']?.forEach((media) {
      if (negotiateOpusNack) {
        ensureOpusNack(media);
      }
      if (media['type'] == 'video') {
        final codec = (media['rtp']?[0]?['codec'] as String?) ?? '';
        final receiveOnly = media['direction'] == 'recvonly';
        if (isSVCCodec(codec) || (receiveOnly && negotiateReceivedVideoDependencyDescriptor)) {
          _ddExtID = ensureVideoDDExtension(media, sdpParsed['media'] ?? const [], _ddExtID);
        }

        // mung sdp for codec bitrate setting that can't apply by sendEncoding
        for (var trackbr in _bitrateTrackers) {
          final cid = trackbr.cid;
          if (cid == null) {
            continue;
          }
          final codecPayload = findTrackCodecPayload(media, cid, trackbr.codec);
          if (codecPayload == null) {
            continue;
          }
          if (codecPayload > 0 && connectionStartBitrate != null) {
            applyVideoStartBitrate(media, codecPayload, connectionStartBitrate);
            appliedVideoStartBitrate = true;
          }
          break;
        }
      }
    });

    final mungedSdp = sdp_transform.write(sdpParsed, null);

    try {
      await setMungedSDP(sd: offer, munged: mungedSdp);
    } catch (e) {
      throw NegotiationError(e.toString());
    }
    if (isDisposed) return;
    // setMungedSDP falls back to the unmunged SDP on rejection. Only consume the one-shot
    // hint once the SDP carrying it has been accepted locally.
    if (appliedVideoStartBitrate && offer.sdp == mungedSdp) {
      _hasAppliedVideoStartBitrate = true;
    }
    _localOfferId = offerId;
    if (options?.iceRestart ?? false) {
      _iceRestartOfferId = offerId;
      _iceRestartLocalUfrag = iceUfragOf(offer.sdp);
      _iceRestartRemoteUfrag = null;
      _iceRestartAnswered = false;
      _iceRestartChanged.complete();
    }
    onOffer?.call(offer, offerId);
  }

  /// Id of the last ICE restart offer sent, 0 before the first one. A caller compares it before
  /// and after [createAndSendOffer] to know whether its restart offer went out.
  @internal
  int get iceRestartOfferId => _iceRestartOfferId;

  /// Whether an answer to the last ICE restart offer, or to a later offer, has been applied.
  @internal
  bool get iceRestartAnswered => _iceRestartAnswered;

  /// The last state passed to [updateConnectionState].
  @internal
  rtc.RTCPeerConnectionState? get reportedConnectionState => _reportedConnectionState;

  /// Completes on the next change of [iceRestartAnswered] or [reportedConnectionState], and on
  /// dispose. Read [isDisposed] first, the future is not available after dispose.
  @internal
  Future<void> get iceRestartChanged => _iceRestartChanged.future;

  /// Called by the owner of `pc.onConnectionState` with every connection state change.
  @internal
  void updateConnectionState(rtc.RTCPeerConnectionState state) {
    _reportedConnectionState = state;
    _iceRestartChanged.complete();
  }

  /// Whether the peer connection reports changes of its selected candidate pair, with the ICE
  /// username fragments of its candidates. False until the first report, and on a platform
  /// that does not report them.
  @internal
  bool get reportsSelectedPair => _reportsSelectedPair;

  /// Whether the candidate pair with these username fragments was set up by the last ICE
  /// restart: its local fragment is the one of the restart offer, and its remote one is the one
  /// of the applied answer. Both are new in every restart, so a pair from before the restart, or
  /// one picked for another reason such as a network change, does not match. An empty remote
  /// fragment is accepted, a peer reflexive candidate may not carry one, and the remote can only
  /// have answered the checks of the new local fragment once it applied the restart offer.
  @internal
  bool isIceRestartPair(String? localUfrag, String? remoteUfrag) {
    final restartUfrag = _iceRestartLocalUfrag;
    if (restartUfrag == null || localUfrag != restartUfrag) return false;
    return remoteUfrag == null || remoteUfrag.isEmpty || remoteUfrag == _iceRestartRemoteUfrag;
  }

  /// Whether the latest reported selected candidate pair was set up by the last ICE restart.
  @internal
  bool get selectedPairIsFromIceRestart {
    final pair = _selectedPair;
    return pair != null && isIceRestartPair(pair.local, pair.remote);
  }

  // A platform that never reports a pair, or reports candidates without their username fragment,
  // is told apart by [reportsSelectedPair] staying false.
  void _listenForSelectedCandidatePair() {
    pc.onSelectedCandidatePairChanged = (rtc.RTCIceCandidatePair pair) {
      if (isDisposed) return;
      final local = pair.local.usernameFragment;
      final remote = pair.remote.usernameFragment;
      logger.fine('[$objectId] selected candidate pair changed, ufrag local: $local, remote: $remote');
      // A report without the local fragment cannot be tied to a restart, the stats are read
      // instead.
      if (local == null || local.isEmpty) return;
      _reportsSelectedPair = true;
      _selectedPair = (local: local, remote: remote);
      _iceRestartChanged.complete();
    };
  }

  /// Adds a transceiver and applies [codecPreferences] to it before any offer can include it. An
  /// offer created in between would carry the default codec order, and on iOS and macOS, where a
  /// transceiver is found by its mid, the preferences would then miss it.
  @internal
  Future<rtc.RTCRtpTransceiver> addTransceiver({
    required rtc.MediaStreamTrack track,
    required rtc.RTCRtpMediaType kind,
    required rtc.RTCRtpTransceiverInit init,
    List<rtc.RTCRtpCodecCapability>? codecPreferences,
  }) => _offerLock.synchronized(() async {
    if (isDisposed) throw UnexpectedConnectionState('publisher is closed');
    final transceiver = await pc.addTransceiver(track: track, kind: kind, init: init);
    if (codecPreferences != null) {
      try {
        await transceiver.setCodecPreferences(codecPreferences);
      } catch (e) {
        logger.warning('setCodecPreferences failed: $e');
      }
    }
    return transceiver;
  });

  Future<void> addIceCandidate(rtc.RTCIceCandidate candidate) async {
    if (isDisposed) {
      logger.warning('[$objectId] addIceCandidate() already disposed');
      return;
    }

    final desc = await getRemoteDescription();

    if (desc != null && !restartingIce) {
      await pc.addCandidate(candidate);
      return;
    }

    _pendingCandidates.add(candidate);
  }

  Future<rtc.RTCSessionDescription?> getRemoteDescription() async {
    if (isDisposed) {
      logger.warning('[$objectId] getRemoteDescription() already disposed');
      return null;
    }

    // Checking agains null doesn't work as intended
    // if (pc.iceConnectionState == null) return null;

    try {
      final result = await pc.getRemoteDescription();
      return result;
    } catch (err) {
      logger.warning('pc.getRemoteDescription failed with error: $err');
    }
    return null;
  }

  @visibleForTesting
  List<TrackBitrateInfo> get bitrateTrackers => List.unmodifiable(_bitrateTrackers);

  /// The mid of the transceiver of each track in [_audioFrameTransceivers], by track cid.
  Future<Map<String, String>> _audioFrameMids(String offer) async {
    final registered = _audioFrameTransceivers.entries.toList();
    // On web the stored transceiver is live, so its mid is read as it is. Its sender id is a hash
    // of a wrapper object, which no offer carries and a fresh list could not be matched by.
    if (lkPlatformIs(PlatformType.web)) {
      return readAudioFrameMids({for (final entry in registered) entry.key: () => entry.value.mid});
    }
    // A native transceiver is a snapshot whose mid stays empty. The id of its sender is what
    // libwebrtc writes into the offer's a=msid, so that names the section without a platform call.
    final midByTrackId = midsByMsidTrackId(offer);
    final readers = <String, String? Function()>{};
    final unmatched = <MapEntry<String, rtc.RTCRtpTransceiver>>[];
    for (final entry in registered) {
      final mid = midByTrackId[entry.value.sender.senderId];
      if (mid == null) {
        unmatched.add(entry);
      } else {
        readers[entry.key] = () => mid;
      }
    }
    // Otherwise (the sender id is not in the msid) read the mid from a fresh list. On Android this
    // disposes the transceivers the plugin still holds, so it is only done when needed.
    final fresh = unmatched.isEmpty ? null : await _freshTransceivers();
    if (fresh != null) {
      for (final entry in unmatched) {
        readers[entry.key] = () => midOfSender(fresh, entry.value.sender.senderId);
      }
    }
    return readAudioFrameMids(readers);
  }

  Future<List<rtc.RTCRtpTransceiver>?> _freshTransceivers() async {
    try {
      return await pc.getTransceivers();
    } catch (e) {
      logger.warning('[$objectId] not able to read the transceivers for the audio frame duration: $e');
      return null;
    }
  }

  /// Frame lengths currently registered, by track cid.
  @visibleForTesting
  Map<String, int> get audioFrameDurations => Map.unmodifiable(_audioFrameDurations);

  /// Sends the audio track [cid] in frames of [frameDurationMs], or with WebRTC's default when
  /// null. Takes effect with the next answer, so call it before negotiating the track. Also
  /// forgets the track's transceiver, so none from an earlier publish is read; register the new
  /// one with [setTrackAudioFrameTransceiver].
  void setTrackAudioFrameDuration(String cid, int? frameDurationMs) {
    _audioFrameTransceivers.remove(cid);
    if (frameDurationMs == null) {
      _audioFrameDurations.remove(cid);
    } else {
      _audioFrameDurations[cid] = frameDurationMs;
    }
  }

  /// Names the [transceiver] sending the audio track [cid], so its mid finds the track's section
  /// in the answer. Does nothing for a track without a frame duration.
  void setTrackAudioFrameTransceiver(String cid, rtc.RTCRtpTransceiver? transceiver) {
    if (transceiver == null || !_audioFrameDurations.containsKey(cid)) return;
    _audioFrameTransceivers[cid] = transceiver;
  }

  /// Transceivers currently registered for frame lengths, by track cid.
  @visibleForTesting
  Map<String, rtc.RTCRtpTransceiver> get audioFrameTransceivers => Map.unmodifiable(_audioFrameTransceivers);

  void setTrackBitrateInfo(TrackBitrateInfo info) {
    // One entry per cid. A LocalTrack keeps its cid across unpublish and republish, and
    // `computeConnectionStartBitrate` stops at the first entry whose cid the section carries,
    // so a leftover entry would shadow the republished track's new target — and with a stale
    // sub-floor target it would suppress the hint entirely. Replacing also keeps the list from
    // growing for the lifetime of the connection.
    _bitrateTrackers.removeWhere((e) => e.cid != null && e.cid == info.cid);
    _bitrateTrackers.add(info);
  }

  /// Adds the dependency descriptor extension to an SVC video section. Offers
  /// now go through [ensureVideoDDExtension], which keeps one id for the whole
  /// bundle; this per-section variant is kept for compatibility.
  @Deprecated('Use Transport.ensureVideoDDExtension')
  bool ensureVideoDDExtensionForSVC(
    Map<String, dynamic> media,
    String? type,
    num port,
    String protocol,
    String? payloads,
  ) {
    final codec = media['rtp']?[0]?['codec']?.toLowerCase();
    if (!isSVCCodec(codec ?? '')) {
      return false;
    }
    final ddFound = (media['ext'] as List<dynamic>?)?.any((e) => e['uri'] == ddExtensionURI) ?? false;
    if (!ddFound) {
      _ddExtID = ensureVideoDDExtension(media, [media], _ddExtID);
    }
    return ddFound;
  }

  /// Adds the AV1 dependency descriptor extension to [media] unless it is
  /// already there, and returns the id it is mapped to so the caller can pass it
  /// back in as [ddExtID] (0 when no id has been chosen yet). Returns [ddExtID]
  /// unchanged when no id is consistent for the whole bundle.
  ///
  /// A bundle has to map one URI to one id, so an id already used for the
  /// extension anywhere in [allMedia] wins over both the cached one and a fresh
  /// one: libwebrtc advertises the extension on sections it can send on, and an
  /// earlier offer may have munged it into others. In single PC mode sending and
  /// receiving sections share the bundle, which is where a per-section id clashes.
  @internal
  static int ensureVideoDDExtension(Map<String, dynamic> media, List<dynamic> allMedia, int ddExtID) {
    final id = _ddExtensionIdFor(allMedia, ddExtID);
    if (id == null) return ddExtID;
    final ext = (media['ext'] as List<dynamic>?) ?? (media['ext'] = <dynamic>[]);
    if (!ext.any((e) => e['uri'] == ddExtensionURI)) {
      ext.add({'value': id, 'uri': ddExtensionURI});
    }
    return id;
  }

  static int? _ddExtensionIdFor(List<dynamic> allMedia, int cachedId) {
    final mapped = _mappedExtensionId(allMedia, ddExtensionURI);
    if (mapped != null) {
      // an id that also stands for another URI is what the bundle is rejected
      // over, and libwebrtc's half of the map is not ours to renumber
      return _usedForOtherUri(allMedia, mapped, ddExtensionURI) ? null : mapped;
    }
    // reusing the last offer's id keeps the mapping stable across renegotiations,
    // as long as libwebrtc has not since given it to one of its own extensions.
    // A cached id above 14 is the two-byte form, which #1385 ties to a subscriber
    // that decodes VP8 key frames only, so drop it when a one-byte id is still free.
    if (cachedId != 0 && !_usedForOtherUri(allMedia, cachedId, ddExtensionURI)) {
      if (cachedId <= 14) return cachedId;
      final fresh = _unusedExtensionId(allMedia);
      return fresh <= 14 ? fresh : cachedId;
    }
    return _unusedExtensionId(allMedia);
  }

  static Iterable<Map<dynamic, dynamic>> _extensions(List<dynamic> allMedia) sync* {
    for (final media in allMedia) {
      final ext = media['ext'];
      if (ext is List) yield* ext.whereType<Map<dynamic, dynamic>>();
    }
  }

  static int? _mappedExtensionId(List<dynamic> allMedia, String uri) {
    for (final e in _extensions(allMedia)) {
      if (e['uri'] == uri) return e['value'] as int;
    }
    return null;
  }

  static bool _usedForOtherUri(List<dynamic> allMedia, int id, String uri) =>
      _extensions(allMedia).any((e) => e['value'] == id && e['uri'] != uri);

  /// Above every id in use, so it is less likely to be an id libwebrtc allocates
  /// next, and stepping over 15, which RFC 8285 reserves. If that id would be above
  /// 14, the lowest unused one-byte id is used instead.
  ///
  /// One-byte RTP header extension ids are 1..14. When the next id would be above
  /// 14, use the lowest unused id in that range if one is left: #1385 shows a
  /// subscriber decoding only VP8 key frames when the dependency descriptor is
  /// mapped to 16, which happens once audio has taken the low ids and 14 is used.
  static int _unusedExtensionId(List<dynamic> allMedia) {
    final used = <int>{};
    var maxId = 0;
    for (final e in _extensions(allMedia)) {
      final value = e['value'] as int;
      used.add(value);
      if (value > maxId) maxId = value;
    }
    final next = maxId + 1 == 15 ? 16 : maxId + 1;
    if (next <= 14) return next;
    for (var id = 1; id <= 14; id++) {
      if (!used.contains(id)) return id;
    }
    return next;
  }

  /// Creates and applies an answer accepting the server's offered Opus NACK.
  Future<rtc.RTCSessionDescription> createAndSetAnswer(rtc.RTCSessionDescription offer) async {
    final answer = await pc.createAnswer();
    final munged = mungeOpusNackForAnswer(answer.sdp ?? '', offer.sdp ?? '');
    await setMungedSDP(sd: answer, munged: munged == answer.sdp ? null : munged);
    return answer;
  }

  Future<void> setMungedSDP({required rtc.RTCSessionDescription sd, String? munged, bool? remote}) async {
    if (munged != null) {
      final originalSdp = sd.sdp;
      sd.sdp = munged;
      try {
        logger.fine('setting munged ${remote == true ? 'remote' : 'local'}');
        logger.finer('description munged: $munged ');
        if (remote == true) {
          await pc.setRemoteDescription(sd);
        } else {
          await pc.setLocalDescription(sd);
        }
        return;
      } catch (e) {
        logger.warning('not able to set ${sd.type}, falling back to unmodified sdp error: $e, sdp: $munged ');
        sd.sdp = originalSdp;
      }
    }

    try {
      if (remote == true) {
        await pc.setRemoteDescription(sd);
      } else {
        await pc.setLocalDescription(sd);
      }
    } catch (e) {
      // this error cannot always be caught.ght
      logger.warning('unable to set ${sd.type}, error: $e, sdp: ${sd.sdp}');
      rethrow;
    }
  }
}

/// The ICE username fragment of a session description, null when it has none.
@internal
String? iceUfragOf(String? sdp) => sdp == null ? null : RegExp(r'a=ice-ufrag:(\S+)').firstMatch(sdp)?.group(1);
