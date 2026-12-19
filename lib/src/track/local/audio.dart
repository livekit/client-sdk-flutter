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

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show PlatformException;

import 'package:collection/collection.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../../audio/audio_engine_error.dart';
import '../../audio/audio_manager.dart';
import '../../events.dart';
import '../../internal/events.dart';
import '../../logger.dart';
import '../../options.dart';
import '../../proto/livekit_models.pb.dart' as lk_models;
import '../../stats/audio_source_stats.dart';
import '../../stats/stats.dart';
import '../../support/native.dart';
import '../../support/platform.dart';
import '../../types/other.dart';
import '../audio_management.dart';
import '../options.dart' as track_options;
import 'local.dart';

/// The processing options the audio device module is started with for [options].
///
/// `bypassVoiceProcessing` already strips every processing constraint in
/// [AudioCaptureOptions.toMediaConstraintsMap], so the audio device module has
/// to hear the same thing. Otherwise it keeps Apple voice processing requested
/// and the session stays on a chat mode, where Apple documents that an app not
/// using Voice Processing I/O gets reduced processing and "a lower playback
/// level" — leaving remote audio close to inaudible.
@internal
track_options.AudioProcessingOptions resolveCaptureProcessingOptions(
  track_options.AudioCaptureOptions options,
) => Native.bypassVoiceProcessing ? const track_options.AudioProcessingOptions.noProcessing() : options.processing;

/// The voice-processing features reported to the server for a local audio track.
///
/// Matches Swift (`AudioCaptureOptions.toFeatures`) and Android
/// (`LocalAudioTrack.getOptionsFeatures`): an effect is reported when it is
/// enabled, whatever its [track_options.AudioProcessingMode]; the mode only
/// picks the implementation.
///
/// [sourceSettings] are the capture settings the browser reports
/// (`MediaStreamTrack.getSettings()`). When given, a boolean setting wins over
/// the requested option, as in the JS SDK, because the browser may not honor
/// the request, and a `channelCount` above one reports
/// [lk_models.AudioTrackFeature.TF_STEREO].
@internal
Set<lk_models.AudioTrackFeature> audioProcessingFeatures(
  track_options.AudioProcessingOptions processing, {
  Map<String, dynamic>? sourceSettings,
}) {
  bool resolve(String key, bool requested) {
    final value = sourceSettings?[key];
    return value is bool ? value : requested;
  }

  final channelCount = sourceSettings?['channelCount'];
  return {
    if (resolve('echoCancellation', processing.echoCancellation)) lk_models.AudioTrackFeature.TF_ECHO_CANCELLATION,
    if (resolve('noiseSuppression', processing.noiseSuppression)) lk_models.AudioTrackFeature.TF_NOISE_SUPPRESSION,
    if (resolve('autoGainControl', processing.autoGainControl)) lk_models.AudioTrackFeature.TF_AUTO_GAIN_CONTROL,
    if (channelCount is num && channelCount > 1) lk_models.AudioTrackFeature.TF_STEREO,
  };
}

/// The audio features [publishOptions] contribute to a published track.
@internal
Set<lk_models.AudioTrackFeature> audioPublishFeatures(AudioPublishOptions publishOptions) => {
  if (!publishOptions.dtx) lk_models.AudioTrackFeature.TF_NO_DTX,
  if (publishOptions.preConnect) lk_models.AudioTrackFeature.TF_PRECONNECT_BUFFER,
};

class LocalAudioTrack extends LocalTrack with AudioTrack, LocalAudioManagementMixin {
  // Options used for this track
  @override
  covariant track_options.AudioCaptureOptions currentOptions;

  AudioPublishOptions? lastPublishOptions;

  /// The audio features to report to the server for this track when published
  /// with [publishOptions].
  ///
  /// Processing features follow [currentOptions] as resolved for capture, so
  /// `bypassVoiceProcessing` reports none, and a runtime
  /// [setAudioProcessingOptions] is reflected only once it succeeded. On web
  /// they follow the settings the browser applied.
  @internal
  Set<lk_models.AudioTrackFeature> audioFeatures(AudioPublishOptions publishOptions) => {
    ...audioProcessingFeatures(
      resolveCaptureProcessingOptions(currentOptions),
      sourceSettings: kIsWeb ? _sourceSettings() : null,
    ),
    ...audioPublishFeatures(publishOptions),
  };

  Map<String, dynamic>? _sourceSettings() {
    try {
      return mediaStreamTrack.getSettings();
    } catch (error) {
      logger.warning('failed to read audio track settings: $error');
      return null;
    }
  }

  Future<void> setDeviceId(String deviceId) async {
    if (currentOptions.deviceId == deviceId) {
      return;
    }
    currentOptions = currentOptions.copyWith(deviceId: deviceId);
    if (!muted) {
      await restartTrack();
    }
  }

  /// Applies runtime audio processing options to this local audio track.
  ///
  /// On success, updates [currentOptions] and emits
  /// [LocalTrackOptionsUpdatedEvent]. When the native layer cannot apply the
  /// options, throws [track_options.AudioProcessingException] and leaves
  /// [currentOptions] unchanged.
  ///
  /// Experimental: this API may change in a future release.
  @experimental
  Future<void> setAudioProcessingOptions(track_options.AudioProcessingOptions options) async {
    final nextOptions = currentOptions.copyWith(processing: options);
    final response = await Native.setAudioProcessingOptions(
      mediaStreamTrack.id!,
      options.toMap(),
    );

    _throwIfAudioProcessingFailed(response);

    currentOptions = nextOptions;
    events.emit(
      LocalTrackOptionsUpdatedEvent(
        track: this,
        options: currentOptions,
      ),
    );
  }

  num? _currentBitrate;
  num? get currentBitrate => _currentBitrate;

  @internal
  AudioSenderStats? prevStats;

  @override
  Future<void> startCapture() async {
    await super.startCapture();
    if (lkPlatformSupportsExplicitAudioRecordingStart()) {
      // Recording can start before any policy push (pre-connect audio,
      // pre-join mic). Hand native the resolved Dart policy first — cache-only
      // while the engine is idle — so the session is not left to the native
      // built-in preset.
      await AudioManager.instance.ensureAppleAudioSessionPolicy();
      try {
        // Match Swift: start the ADM before publishing so capture-time audio
        // processing options are applied before WebRTC opens the microphone.
        await Native.startLocalRecording(resolveCaptureProcessingOptions(currentOptions).toMap());
      } on PlatformException catch (error) {
        // Missing microphone permission or an audio session that does not
        // permit recording are not audio processing failures, so they surface
        // as their own exception types.
        throw audioEngineExceptionFrom(error) ??
            track_options.AudioProcessingException(
              _audioProcessingFailureReason(error.code),
              error.message ?? '',
            );
      }
    }
  }

  @override
  Future<bool> monitorStats() async {
    if (events.isDisposed || !isActive) {
      _currentBitrate = 0;
      return false;
    }
    try {
      final stats = await getSenderStats();

      if (stats != null && prevStats != null && sender != null) {
        final bitrate = computeBitrateForSenderStats(stats, prevStats);
        _currentBitrate = bitrate;
        events.emit(AudioSenderStatsEvent(stats: stats, currentBitrate: bitrate));
      }

      prevStats = stats;
    } catch (e) {
      logger.warning('failed to get sender stats: $e');
      return false;
    }
    return true;
  }

  Future<AudioSenderStats?> getSenderStats() async {
    if (sender == null) {
      return null;
    }

    late List<rtc.StatsReport> stats;
    try {
      stats = await sender!.getStats();
    } catch (e) {
      rethrow;
    }

    AudioSenderStats? senderStats;
    for (var v in stats) {
      if (v.type == 'outbound-rtp') {
        senderStats ??= AudioSenderStats(v.id, v.timestamp);
        senderStats.packetsSent = getNumValFromReport(v.values, 'packetsSent');
        senderStats.packetsLost = getNumValFromReport(v.values, 'packetsLost');
        senderStats.bytesSent = getNumValFromReport(v.values, 'bytesSent');
        senderStats.roundTripTime = getNumValFromReport(v.values, 'roundTripTime');
        senderStats.jitter = getNumValFromReport(v.values, 'jitter');

        final c = stats.firstWhereOrNull((element) => element.type == 'codec');
        if (c != null) {
          senderStats.mimeType = getStringValFromReport(c.values, 'mimeType');
          senderStats.payloadType = getNumValFromReport(c.values, 'payloadType');
          senderStats.channels = getNumValFromReport(c.values, 'channels');
          senderStats.clockRate = getNumValFromReport(c.values, 'clockRate');
        }
      } else if (v.type == 'media-source') {
        senderStats ??= AudioSenderStats(v.id, v.timestamp);
        senderStats.audioSourceStats = AudioSourceStats.fromReport(v);
      }
    }
    return senderStats;
  }

  // private constructor
  @internal
  LocalAudioTrack(
    TrackSource source,
    rtc.MediaStream stream,
    rtc.MediaStreamTrack track,
    this.currentOptions,
  ) : super(
        TrackType.AUDIO,
        source,
        stream,
        track,
      );

  /// Creates a new audio track from the default audio input device.
  static Future<LocalAudioTrack> create([
    track_options.AudioCaptureOptions? options,
  ]) async {
    options ??= const track_options.AudioCaptureOptions();
    final stream = await LocalTrack.createStream(options);

    final track = LocalAudioTrack(
      TrackSource.microphone,
      stream,
      stream.getAudioTracks().first,
      options,
    );

    try {
      if (options.processor != null) {
        await track.setProcessor(options.processor);
      }
    } catch (error, stackTrace) {
      try {
        await track.stop();
      } catch (stopError) {
        logger.warning('failed to stop audio track after processor setup failure: $stopError');
      }
      Error.throwWithStackTrace(error, stackTrace);
    }

    return track;
  }
}

void _throwIfAudioProcessingFailed(Map<String, dynamic> response) {
  final code = response['code'] as String?;
  final message = (response['message'] as String?) ?? '';

  final reason = _audioProcessingFailureReason(code);
  switch (code) {
    case 'applied':
    case 'stored':
      return;
    case 'rejectedInvalidCombination':
    case 'rejectedPlatformUnavailable':
    case 'applyFailed':
    case 'unknown':
    case 'rejectedRemoteTrack':
      throw track_options.AudioProcessingException(
        reason,
        message,
      );
    default:
      throw track_options.AudioProcessingException(
        track_options.AudioProcessingFailureReason.unknown,
        _unknownAudioProcessingMessage(code, message),
      );
  }
}

track_options.AudioProcessingFailureReason _audioProcessingFailureReason(String? code) {
  switch (code) {
    case 'rejectedInvalidCombination':
      return track_options.AudioProcessingFailureReason.invalidCombination;
    case 'rejectedPlatformUnavailable':
      return track_options.AudioProcessingFailureReason.platformUnavailable;
    case 'applyFailed':
      return track_options.AudioProcessingFailureReason.applyFailed;
    default:
      return track_options.AudioProcessingFailureReason.unknown;
  }
}

String _unknownAudioProcessingMessage(String? code, String message) {
  final trimmed = message.trim();
  if (trimmed.isNotEmpty) {
    return trimmed;
  }
  if (code != null && code.isNotEmpty) {
    return 'Unknown audio processing result code: $code.';
  }
  return '';
}
