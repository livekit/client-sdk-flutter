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
import 'package:flutter/widgets.dart';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../../audio/audio_engine_error.dart';
import '../../audio/audio_frame_capture.dart';
import '../../events.dart';
import '../../exceptions.dart';
import '../../extensions.dart';
import '../../internal/events.dart';
import '../../logger.dart';
import '../../participant/remote.dart';
import '../../support/native.dart';
import '../../support/platform.dart';
import '../../support/sdk_logger.dart';
import '../../telemetry/telemetry.dart';
import '../../types/other.dart';
import '../options.dart';
import '../processor.dart';
import '../processor_native.dart' if (dart.library.js_interop) '../processor_web.dart';
import '../remote/audio.dart';
import '../remote/video.dart';
import '../track.dart';
import '../video_track_view_registration.dart';
import 'audio.dart';
import 'video.dart';

/// Used to group [LocalVideoTrack] and [RemoteVideoTrack].
mixin VideoTrack on Track {
  /// The views attached to this track. Set by [VideoTrackRenderer] and read by
  /// the visibility observer to compute adaptive-stream dimensions.
  @internal
  final List<VideoTrackViewRegistration> viewRegistrations = [];

  @internal
  VoidCallback? onVideoViewBuild;

  @internal
  VideoTrackViewRegistration addViewRegistration({
    AdaptiveStreamPixelDensity pixelDensity = AdaptiveStreamPixelDensity.auto,
  }) {
    final registration = VideoTrackViewRegistration(pixelDensity: pixelDensity);
    viewRegistrations.add(registration);
    return registration;
  }

  @internal
  void removeViewRegistration(VideoTrackViewRegistration registration) {
    viewRegistrations.remove(registration);
  }
}

/// Used to group [LocalAudioTrack] and [RemoteAudioTrack].
mixin AudioTrack on Track {
  final Map<AudioRendererOptions, _AudioCaptureGroup> _captureGroups = {};

  /// Register a callback to receive raw PCM audio frames from this track.
  ///
  /// Multiple renderers with different [options] each get their own capture
  /// pipeline. Renderers sharing the same options share a single capture.
  ///
  /// Returns a function that, when called, removes this renderer.
  /// When the last renderer for a given options config is removed, that
  /// capture stops automatically.
  CancelListenFunc addAudioRenderer({
    required AudioFrameCallback onFrame,
    AudioRendererOptions options = const AudioRendererOptions(),
  }) {
    final group = _captureGroups.putIfAbsent(
      options,
      () => _AudioCaptureGroup(track: mediaStreamTrack, options: options),
    );
    group.renderers.add(onFrame);

    return () async {
      group.renderers.remove(onFrame);
      if (group.renderers.isEmpty) {
        _captureGroups.remove(options);
        await group.stop();
      }
    };
  }

  @override
  Future<void> startCapture() async {
    logger.fine('AudioTrack.startCapture()');
  }

  @override
  Future<void> stopCapture() async {
    logger.fine('AudioTrack.stopCapture()');
    for (final group in _captureGroups.values) {
      await group.stop();
    }
    _captureGroups.clear();
  }
}

class _AudioCaptureGroup {
  final List<AudioFrameCallback> renderers = [];
  late final Future<void> _startFuture;
  AudioFrameCapture? _capture;
  StreamSubscription? _subscription;

  _AudioCaptureGroup({
    required rtc.MediaStreamTrack track,
    required AudioRendererOptions options,
  }) {
    _startFuture = _start(track, options);
  }

  Future<void> _start(rtc.MediaStreamTrack track, AudioRendererOptions options) async {
    final capture = createAudioFrameCapture();
    _capture = capture;

    final result = await capture.start(
      track: track,
      rendererId: Track.uuid.v4(),
      sampleRate: options.sampleRate,
      channels: options.channels,
      format: options.format,
    );

    if (!result) {
      logger.warning('Failed to start audio capture for renderer');
      return;
    }

    _subscription = capture.frameStream.listen((frame) {
      for (final renderer in List.of(renderers)) {
        renderer(frame);
      }
    });
  }

  Future<void> stop() async {
    await _startFuture;
    await _subscription?.cancel();
    _subscription = null;
    await _capture?.stop();
    _capture = null;
  }
}

/// Base class for [LocalAudioTrack] and [LocalVideoTrack].
abstract class LocalTrack extends Track {
  /// Options used for this track
  abstract LocalTrackOptions currentOptions;

  bool _published = false;
  bool get isPublished => _published;

  String? codec;

  bool _stopped = false;

  TrackProcessor? _processor;

  TrackProcessor? get processor => _processor;

  LocalTrack(TrackType kind, TrackSource source, rtc.MediaStream mediaStream, rtc.MediaStreamTrack mediaStreamTrack)
    : super(
        kind,
        source,
        mediaStream,
        mediaStreamTrack,
      ) {
    mediaStreamTrack.onEnded = () {
      logger.fine('MediaStreamTrack.onEnded()');
      events.emit(TrackEndedEvent(track: this));
    };
  }

  /// Mutes this [LocalTrack]. This will stop the sending of track data
  /// and notify the [RemoteParticipant] with [TrackMutedEvent].
  /// Returns true if muted, false if unchanged.
  Future<bool> mute({bool stopOnMute = true}) async {
    logger.fine('LocalTrack.mute() muted: $muted');
    if (muted) return false; // already muted
    await disable();
    if (!skipStopForTrackMute() && stopOnMute) {
      await _stopKeepingProcessor();
    }
    updateMuted(true, shouldSendSignal: true);
    return true;
  }

  /// Un-mutes this [LocalTrack]. This will re-start the sending of track data
  /// and notify the [RemoteParticipant] with [TrackUnmutedEvent].
  /// Returns true if un-muted, false if unchanged.
  Future<bool> unmute({bool stopOnMute = true}) async {
    logger.fine('LocalTrack.unmute() muted: $muted');
    if (!muted) return false; // already un-muted
    if (!skipStopForTrackMute() && stopOnMute) {
      await restartTrack();
    }
    await enable();
    updateMuted(false, shouldSendSignal: true);
    return true;
  }

  @override
  Future<bool> stop() async {
    final didStop = await _disposeMediaTrack(await super.stop());
    // Also runs when a stop-on-mute already stopped the media track and kept
    // the processor for the restart.
    try {
      await stopProcessor();
    } catch (error) {
      logger.severeWithDetails('LocalTrack.stopProcessor did throw', 'LocalTrack.stopProcessor did throw: $error');
    }
    return didStop;
  }

  // Keeps the processor, which restartTrack restarts on the new media track.
  Future<bool> _stopKeepingProcessor() async => _disposeMediaTrack(await super.stop());

  // Takes the result of super.stop() because stop() has to call it directly
  // (Track.stop is @mustCallSuper).
  Future<bool> _disposeMediaTrack(bool trackStopped) async {
    final didStop = trackStopped || !_stopped;
    if (didStop) {
      logger.fine('Stopping mediaStreamTrack...');
      try {
        await mediaStreamTrack.stop();
      } catch (error) {
        logger.severeWithDetails('MediaStreamTrack.stop() did throw', 'MediaStreamTrack.stop() did throw $error');
      }
      try {
        await mediaStream.dispose();
      } catch (error) {
        logger.severeWithDetails('MediaStreamTrack.dispose() did throw', 'MediaStreamTrack.dispose() did throw $error');
      }
      _stopped = true;
    }
    return didStop;
  }

  /// Creates a [rtc.MediaStream] from [LocalTrackOptions].
  @internal
  static Future<rtc.MediaStream> createStream(LocalTrackOptions options) async {
    try {
      return await _createStream(options);
    } catch (error) {
      RoomTelemetry.captureFailed(options, error);
      rethrow;
    }
  }

  static Future<rtc.MediaStream> _createStream(
    LocalTrackOptions options,
  ) async {
    final constraints = <String, dynamic>{
      'audio': options is AudioCaptureOptions
          ? options.toMediaConstraintsMap()
          : options is ScreenShareCaptureOptions
          ? (options).captureScreenAudio
          : false,
      'video': options is VideoCaptureOptions ? options.toMediaConstraintsMap() : false,
    };

    if (options is AudioCaptureOptions && lkPlatformIsApple()) {
      // The WebRTC audio device only checks microphone permission and fails
      // when it is missing, so the SDK requests it before opening the mic. On
      // iOS this fails fast while the app is not in the foreground instead of
      // suspending getUserMedia (and the publish queue behind it) on a prompt
      // the system cannot show yet.
      try {
        await Native.ensureMicrophoneAccess();
      } on PlatformException catch (error) {
        throw audioEngineExceptionFrom(error) ??
            TrackCreateException(error.message ?? 'Microphone permission is not granted');
      }
    }

    final rtc.MediaStream stream;
    if (options is ScreenShareCaptureOptions) {
      if (kIsWeb) {
        if (options.preferCurrentTab) {
          constraints['preferCurrentTab'] = true;
        }
        if (options.selfBrowserSurface != null) {
          constraints['selfBrowserSurface'] = options.selfBrowserSurface!;
        }

        // Remove resolution settings to fix low-resolution screen share on Safari 17.
        // related bug: https://bugs.webkit.org/show_bug.cgi?id=263015
        if (lkBrowser() == BrowserType.safari && lkBrowserVersion().major == 17) {
          constraints['video'] = true;
        }
      }
      stream = await rtc.navigator.mediaDevices.getDisplayMedia(constraints);
    } else {
      // options is CameraVideoTrackOptions
      stream = await rtc.navigator.mediaDevices.getUserMedia(constraints);
    }

    // Check if the stream looks good
    if ((options is VideoCaptureOptions && stream.getVideoTracks().isEmpty) ||
        (options is AudioCaptureOptions && stream.getAudioTracks().isEmpty)) {
      throw TrackCreateException('Failed to create stream, at least 1 video or audio track should exist');
    }
    return stream;
  }

  /// Restarts the track with new options. This is useful when switching between
  /// front and back cameras.
  Future<void> restartTrack([
    LocalTrackOptions? options,
  ]) async {
    if (sender == null) throw TrackCreateException('could not restart track');
    if (options != null && currentOptions.runtimeType != options.runtimeType) {
      throw Exception('options must be a ${currentOptions.runtimeType}');
    }

    currentOptions = options ?? currentOptions;

    // stop if not already stopped...
    await _stopKeepingProcessor();

    // create new track with options
    final newStream = await LocalTrack.createStream(currentOptions);
    final newTrack = newStream.getTracks().first;

    // set new stream & track to this object
    updateMediaStreamAndTrack(newStream, newTrack);

    // Restart the processor on the new track before the sender gets it, so
    // the sender carries the processed track when the processor has one.
    final processor = _processor;
    if (processor != null) {
      try {
        await processor.restart(
          kind == TrackType.VIDEO ? VideoProcessorOptions(track: newTrack) : AudioProcessorOptions(track: newTrack),
        );
        final processedTrack = processor.processedTrack;
        if (processedTrack != null) {
          setProcessedTrack(processedTrack);
        }
      } catch (error) {
        logger.severeWithDetails('TrackProcessor.restart() did throw', 'TrackProcessor.restart() did throw $error');
      }
    }

    // replace track on sender
    try {
      await sender?.replaceTrack(mediaStreamTrack);
      if (this is LocalVideoTrack) {
        final videoTrack = this as LocalVideoTrack;
        await videoTrack.replaceTrackForMultiCodecSimulcast(mediaStreamTrack);
      }
    } catch (error) {
      logger.severeWithDetails('RTCRtpSender.replaceTrack() did throw', 'RTCRtpSender.replaceTrack() did throw $error');
    }

    // mark as started
    await start();

    // notify so VideoView can re-compute mirror mode if necessary
    events.emit(
      LocalTrackOptionsUpdatedEvent(
        track: this,
        options: currentOptions,
      ),
    );
  }

  Future<void> setProcessor(TrackProcessor? processor) async {
    if (processor == null) {
      return;
    }

    if (_processor != null) {
      await stopProcessor();
    }

    _processor = processor;

    final processorOptions = kind == TrackType.VIDEO
        ? VideoProcessorOptions(track: mediaStreamTrack)
        : AudioProcessorOptions(track: mediaStreamTrack);

    await _processor!.init(processorOptions);

    if (_processor?.processedTrack != null) {
      setProcessedTrack(processor.processedTrack!);
    }

    logger.fine('processor initialized');

    events.emit(TrackProcessorUpdateEvent(track: this, processor: _processor));
  }

  @internal
  Future<void> stopProcessor({bool keepElement = false}) async {
    if (_processor == null) return;

    logger.fine('stopping processor');
    await _processor?.destroy();
    _processor = null;

    if (!keepElement) {
      // processorElement?.remove();
      // processorElement = null;
    }

    // apply original track constraints in case the processor changed them
    //await this._mediaStreamTrack.applyConstraints(this._constraints);
    // force re-setting of the mediaStreamTrack on the sender
    //await this.setMediaStreamTrack(this._mediaStreamTrack, true);

    events.emit(TrackProcessorUpdateEvent(track: this));
  }

  @internal
  @mustCallSuper
  Future<bool> onPublish() async {
    if (_published) {
      // already published
      return false;
    }

    logger.fine('$objectId.publish()');
    _published = true;
    return true;
  }

  @internal
  @mustCallSuper
  Future<bool> onUnpublish() async {
    if (!_published) {
      // already unpublished
      return false;
    }

    logger.fine('$objectId.unpublish()');
    _published = false;
    return true;
  }
}
