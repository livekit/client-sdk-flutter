import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show EventChannel;

import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../events.dart' show AudioVisualizerEvent;
import '../support/native.dart' show Native;
import '../support/platform.dart' show lkPlatformIs, PlatformType;
import '../track/local/local.dart';
import 'audio_visualizer.dart';

class AudioVisualizerNative extends AudioVisualizer {
  StreamSubscription? _streamSubscription;
  String? _trackId;
  Future<void> _operation = Future.value();

  final AudioTrack? _audioTrack;
  final AudioVisualizerOptions visualizerOptions;
  final bool? _isAndroid;

  MediaStreamTrack get mediaStreamTrack => _audioTrack!.mediaStreamTrack;

  AudioVisualizerNative(this._audioTrack, {required this.visualizerOptions}) : _isAndroid = null {
    _initialize();
  }

  @visibleForTesting
  AudioVisualizerNative.forTesting(this._audioTrack, {required this.visualizerOptions, required bool isAndroid})
    : _isAndroid = isAndroid {
    _initialize();
  }

  void _initialize() {
    onDispose(() async {
      await events.dispose();
    });
    onDispose(stop);
  }

  @override
  Future<void> start() => _serialize(() async {
    if (isDisposed || _trackId != null) return;

    final trackId = mediaStreamTrack.id!;
    final started = await Native.startVisualizer(
      trackId,
      isCentered: visualizerOptions.centeredBands,
      barCount: visualizerOptions.barCount,
      visualizerId: visualizerId,
      smoothTransition: visualizerOptions.smoothTransition,
    );

    if ((_isAndroid ?? lkPlatformIs(PlatformType.android)) && !started) {
      final stopped = await Native.stopVisualizer(trackId, visualizerId: visualizerId);
      if (!stopped) _trackId = trackId;
      return;
    }
    _trackId = trackId;
    if (isDisposed) return;
    final eventChannel = EventChannel('io.livekit.audio.visualizer/eventChannel-$trackId-$visualizerId');
    _streamSubscription = eventChannel.receiveBroadcastStream().listen((event) {
      if (isDisposed) return;
      events.emit(AudioVisualizerEvent(track: _audioTrack!, event: event));
    });
  });

  @override
  Future<void> stop() => _serialize(() async {
    final trackId = _trackId;
    if (trackId == null) return;
    try {
      await _streamSubscription?.cancel();
    } finally {
      _streamSubscription = null;
      final stopped = await Native.stopVisualizer(trackId, visualizerId: visualizerId);
      if (stopped || !(_isAndroid ?? lkPlatformIs(PlatformType.android))) {
        _trackId = null;
      }
    }
  });

  Future<void> _serialize(Future<void> Function() action) {
    final next = _operation.then((_) => action());
    _operation = next.catchError((Object _) {});
    return next;
  }
}

AudioVisualizer createVisualizerImpl(AudioTrack track, {AudioVisualizerOptions? options}) =>
    AudioVisualizerNative(track, visualizerOptions: options ?? AudioVisualizerOptions());
