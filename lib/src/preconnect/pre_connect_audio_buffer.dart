// Copyright 2025 LiveKit, Inc.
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

import 'package:meta/meta.dart';
import 'package:synchronized/synchronized.dart' as sync;
import 'package:uuid/uuid.dart';

import '../audio/audio_frame_capture.dart';
import '../core/room.dart';
import '../events.dart';
import '../logger.dart';
import '../options.dart';
import '../participant/local.dart';
import '../support/byte_ring_buffer.dart';
import '../support/native.dart';
import '../support/platform.dart';
import '../support/reusable_completer.dart';
import '../track/local/audio.dart';
import '../types/data_stream.dart';
import '../types/other.dart';
import '../types/participant_state.dart';

typedef PreConnectOnError = void Function(Object error);

/// Captures and buffers microphone audio before a room connection completes.
///
/// This is used by `Room.withPreConnectAudio` to reduce perceived latency for
/// voice agent experiences: the microphone can begin recording while the app is
/// still connecting and dispatching an agent, then the buffered audio is sent
/// once the agent becomes active.
///
/// Audio is buffered in memory and bounded by [defaultMaxSize].
/// If it overflows, the oldest audio is dropped until the agent is ready.
class PreConnectAudioBuffer {
  /// Topic used to send the buffered audio stream to agents.
  static const String dataTopic = 'lk.agent.pre-connect-audio-buffer';

  static const int defaultMaxSize = 10 * 1024 * 1024; // 10MB
  static const int defaultSampleRate = 24000; // Hz
  static const int defaultChunkSize = 64 * 1024; // 64KB chunks for streaming

  // Reference to the room
  final Room _room;

  // Internal states
  bool _isRecording = false;
  bool _isBufferSent = false;
  final _recordingLifecycle = sync.Lock();
  Object? _recordingOwner;
  Object? _pendingTrackOwner;

  /// The current recording operation, captured before asynchronous work.
  @internal
  Object? get recordingOwner => _recordingOwner;

  /// Start a wrapped operation and capture its own readiness future before
  /// it can be replaced by a reset or another recording.
  @internal
  Future<(Object, Future<void>)> startRecordingForOperation({
    required Duration timeout,
    PreConnectOnError? onError,
  }) async {
    final (owner, ready, acquire) = await _recordingLifecycle.synchronized(() {
      if (_pendingTrackOwner != null) {
        throw StateError('Pre-connect recording is starting');
      }
      final owner = Object();
      _recordingOwner = owner;
      _onError = onError;
      final ready = agentReadyFuture;
      // The operation can outlive the recording (including a readiness error).
      unawaited(ready.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
      return (owner, ready, _beginRecording(owner, timeout));
    });
    if (acquire) await _acquireRecording(owner, timeout);
    return (owner, ready);
  }

  /// Cleanup may only mutate the recording that initiated it. Serialize the
  /// identity check and native cleanup with new starts and ordinary resets.
  @internal
  Future<void> resetRecordingIfCurrent(Object? owner, {Object? withError}) =>
      _recordingLifecycle.synchronized(() async {
        if (!identical(_recordingOwner, owner)) return;
        _recordingOwner = null;
        await _reset(withError: withError);
      });

  @internal
  @visibleForTesting
  Future<LocalAudioTrack> Function() createLocalTrack = LocalAudioTrack.create;

  @internal
  @visibleForTesting
  AudioFrameCapture Function() createCapture = createAudioFrameCapture;

  LocalAudioTrack? _localTrack;
  bool _trackHandedOff = false;
  AudioFrameCapture? _audioCapture;
  StreamSubscription? _streamSubscription;

  PreConnectOnError? _onError;
  final int _requestSampleRate;
  int? _renderedSampleRate;
  int? _renderedChannels;

  bool _nativeRecordingStarted = false;
  bool _hasLoggedOverflow = false;
  final ByteRingBuffer _buffer = ByteRingBuffer(defaultMaxSize);
  Timer? _timeoutTimer;
  CancelListenFunc? _participantStateListener;

  final ReusableCompleter<void> _agentReadyManager = ReusableCompleter<void>();

  PreConnectAudioBuffer(
    this._room, {
    PreConnectOnError? onError,
    int sampleRate = defaultSampleRate,
  }) : _onError = onError,
       _requestSampleRate = sampleRate;

  /// Whether pre-connect recording is currently active.
  bool get isRecording => _isRecording;

  /// Number of buffered bytes currently stored.
  int get bufferedSize => _buffer.length;

  /// The local audio track used for recording while pre-connecting.
  LocalAudioTrack? get localTrack => _localTrack;

  Future<LocalTrackPublishedEvent>? _localTrackPublishedEvent;

  /// A published track is owned by the local participant, not the buffer.
  @internal
  bool get hasPublishedTrack => _trackHandedOff;

  /// Invalidate publication immediately, before asynchronous room teardown.
  @internal
  void invalidateForTeardown() => _recordingOwner = null;

  /// Publish the current buffer track. The participant takes ownership at
  /// publication registration, not when negotiation starts or finishes.
  @internal
  Future<void> publishTo(LocalParticipant participant, AudioPublishOptions options) async {
    final track = _localTrack;
    final owner = _recordingOwner;
    if (track == null || owner == null || !_isRecording || _trackHandedOff) return;
    bool isCurrent() =>
        identical(_recordingOwner, owner) &&
        identical(_localTrack, track) &&
        _isRecording &&
        !_trackHandedOff &&
        !track.isDisposed &&
        identical(_room.localParticipant, participant) &&
        !participant.isDisposed;
    if (!isCurrent()) return;
    await participant.publishPreConnectAudioTrack(
      track,
      publishOptions: options,
      isCurrent: isCurrent,
    );
  }

  /// Called synchronously by LocalParticipant when the publication owns the
  /// exact track. It also covers callers that publish a buffer track directly.
  @internal
  void didPublishTrack(LocalAudioTrack track) {
    if (identical(_localTrack, track)) _trackHandedOff = true;
  }

  Future<void> _disposeUnpublishedTrack() async {
    final track = _localTrack;
    if (track == null || _trackHandedOff) return;
    // Detach before disposal so an in-flight publication fails its owner check.
    _localTrack = null;
    if (!track.isDisposed) await track.dispose();
  }

  /// Completes when an agent becomes active and the buffer has been sent.
  ///
  /// If the configured timeout elapses before an agent becomes active, this
  /// future completes with an error.
  Future<void> get agentReadyFuture => _agentReadyManager.future;

  /// Puts the buffer into its recording state without touching the
  /// microphone, so tests can check what the Room does with a live buffer
  /// where no audio device exists.
  @internal
  @visibleForTesting
  void markRecordingForTesting() {
    if (!_isRecording) _recordingOwner = Object();
    _isRecording = true;
  }

  /// Starts capturing audio into an in-memory buffer.
  ///
  /// [timeout] controls how long to wait for an agent to become active. When the
  /// agent becomes active, buffered audio is sent automatically and
  /// [agentReadyFuture] completes. If the timeout is reached first,
  /// [agentReadyFuture] completes with an error and callers should [reset] the
  /// buffer.
  ///
  /// Requires microphone permission. On iOS/macOS it is requested here while
  /// the app is in the foreground. Throws a [TrackCreateException] when it is
  /// denied or cannot be requested (app not in the foreground).
  Future<void> startRecording({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final owner = await _recordingLifecycle.synchronized(() {
      if (_isRecording) {
        logger.warning('Already recording');
        return null;
      }
      final owner = Object();
      _recordingOwner = owner;
      _beginRecording(owner, timeout);
      return owner;
    });
    if (owner != null) await _acquireRecording(owner, timeout);
  }

  bool _beginRecording(Object owner, Duration timeout) {
    if (_isRecording) {
      logger.warning('Already recording');
      return false;
    }
    _isRecording = true;
    _pendingTrackOwner = owner;
    _agentReadyManager.setTimer(timeout, timeoutReason: 'Agent did not become ready within timeout');
    return true;
  }

  // Microphone permission may remain pending indefinitely. Do not hold the
  // lifecycle lock during acquisition, and never install a late track after
  // reset, stop or disconnect has invalidated its owner.
  Future<void> _acquireRecording(Object owner, Duration timeout) async {
    if (!identical(_recordingOwner, owner)) {
      throw StateError('Pre-connect recording was cancelled');
    }
    final LocalAudioTrack track;
    try {
      track = await createLocalTrack();
    } catch (error) {
      await _recordingLifecycle.synchronized(() async {
        if (!identical(_recordingOwner, owner) || !identical(_pendingTrackOwner, owner)) return;
        logger.severe('[Preconnect audio] failed to create local track: $error');
        _notifyError(error);
        _recordingOwner = null;
        await _stopRecording(withError: error);
      });
      rethrow;
    }
    final installed = await _recordingLifecycle.synchronized(() async {
      if (!identical(_recordingOwner, owner) || !identical(_pendingTrackOwner, owner)) return false;
      _pendingTrackOwner = null;
      _localTrack = track;
      _trackHandedOff = false;
      try {
        await _startCapture(owner, timeout);
      } catch (error) {
        if (identical(_recordingOwner, owner)) {
          _notifyError(error);
          _recordingOwner = null;
        }
        try {
          await _stopRecording(withError: error);
        } finally {
          _localTrack = null;
          await track.dispose();
        }
        rethrow;
      }
      return true;
    });
    if (!installed) {
      await track.dispose();
      throw StateError('Pre-connect recording was cancelled');
    }
  }

  void _ensureRecordingCurrent(Object owner) {
    if (!identical(_recordingOwner, owner)) {
      throw StateError('Pre-connect recording was cancelled');
    }
  }

  Future<void> _startCapture(Object owner, Duration timeout) async {
    logger.fine('[Preconnect audio] created local track ${_localTrack!.mediaStreamTrack.id}');

    final rendererId = Uuid().v4();
    logger.info('Starting audio renderer with rendererId: $rendererId');

    _audioCapture = createCapture();
    final result = await _audioCapture!.start(
      track: _localTrack!.mediaStreamTrack,
      rendererId: rendererId,
      sampleRate: _requestSampleRate,
      channels: 1,
      format: AudioFormat.Int16,
    );

    if (!result) {
      throw StateError('Failed to start audio renderer ($result)');
    }
    _ensureRecordingCurrent(owner);
    await _localTrack!.start();
    _nativeRecordingStarted = lkPlatformSupportsExplicitAudioRecordingStart();
    _ensureRecordingCurrent(owner);

    logger.info('startAudioRenderer result: $result');

    _streamSubscription = _audioCapture!.frameStream.listen((frame) {
      if (!_isRecording) return;

      _renderedSampleRate = frame.sampleRate;
      _renderedChannels = frame.channels;

      final didOverflow = _buffer.write(frame.data);
      if (didOverflow && !_hasLoggedOverflow) {
        _hasLoggedOverflow = true;
        logger.warning(
          '[Preconnect audio] buffer exceeded ${defaultMaxSize ~/ 1024}KB, dropping oldest audio until agent is ready',
        );
      }
    });

    // Listen for agent readiness and send the buffer when active.
    _participantStateListener = _room.events.on<ParticipantStateUpdatedEvent>(
      filter: (event) => event.participant.kind == ParticipantKind.AGENT && event.state == ParticipantState.active,
      (event) async {
        final owner = _recordingOwner;
        if (owner == null) return;
        logger.info('[Preconnect audio] Agent is active: ${event.participant.identity}');
        try {
          await sendAudioData(agents: [event.participant.identity]);
          if (identical(_recordingOwner, owner)) _agentReadyManager.complete();
        } catch (error) {
          if (identical(_recordingOwner, owner)) {
            _agentReadyManager.completeError(error);
            _notifyError(error);
          }
        }
      },
    );

    final recordingTrack = _localTrack;
    final published = _room.events.waitFor<LocalTrackPublishedEvent>(
      duration: Duration(seconds: 10),
      filter: (event) =>
          event.participant == _room.localParticipant && identical(event.publication.track, recordingTrack),
    );
    _localTrackPublishedEvent = published;
    // Reset may abandon this wait before it times out. Keep the exact future
    // available for sendAudioData, but prevent an unobserved timeout.
    unawaited(published.then<void>((_) {}, onError: (Object _, StackTrace _) {}));

    // Emit the started event
    _room.events.emit(
      PreConnectAudioBufferStartedEvent(
        sampleRate: _requestSampleRate,
        timeout: timeout,
      ),
    );
  }

  /// Stops recording and releases audio capture resources.
  ///
  /// If [withError] is provided, [agentReadyFuture] completes with that error.
  /// Otherwise, [agentReadyFuture] completes successfully (if not already
  /// completed).
  Future<void> stopRecording({Object? withError}) => _recordingLifecycle.synchronized(() async {
    try {
      await _stopRecording(withError: withError);
    } finally {
      await _disposeUnpublishedTrack();
    }
  });

  Future<void> _stopRecording({Object? withError}) async {
    if (!_isRecording) return;
    _isRecording = false;
    if (_pendingTrackOwner != null) {
      _pendingTrackOwner = null;
      _recordingOwner = null;
    }

    // Cancel the stream subscription.
    await _streamSubscription?.cancel();
    _streamSubscription = null;

    // Stop the audio capture.
    await _audioCapture?.stop();
    _audioCapture = null;

    // Stop explicit native capture only while the buffer owns the microphone.
    // A publication keeps using the microphone after buffering finishes.
    if (_nativeRecordingStarted && !_trackHandedOff) {
      await Native.stopLocalRecording();
    }

    _nativeRecordingStarted = false;

    // Complete agent ready future if not already completed
    withError != null ? _agentReadyManager.completeError(withError) : _agentReadyManager.complete();

    // Emit the stopped event
    _room.events.emit(
      PreConnectAudioBufferStoppedEvent(
        bufferedSize: _buffer.length,
        isBufferSent: _isBufferSent,
      ),
    );

    logger.info('[Preconnect audio] stopped recording');
  }

  /// Stops recording and clears buffered audio and listeners so the instance
  /// can be reused.
  Future<void> reset() {
    // A disconnect invalidates the old wrapper as soon as reset is requested,
    // including when native recording setup is still running.
    invalidateForTeardown();
    return _recordingLifecycle.synchronized(() async {
      _recordingOwner = null;
      await _reset();
    });
  }

  Future<void> _reset({Object? withError}) async {
    try {
      await _stopRecording(withError: withError);
    } finally {
      await _disposeUnpublishedTrack();
    }
    _timeoutTimer?.cancel();
    await _participantStateListener?.call();
    _participantStateListener = null;
    _buffer.clear();

    // The participant releases a handed-off track via its publication.
    _localTrack = null;
    _trackHandedOff = false;

    _agentReadyManager.reset();
    _localTrackPublishedEvent = null;

    // Reset the _isSent flag to allow data sending on next use
    _isBufferSent = false;
    _hasLoggedOverflow = false;
    _renderedSampleRate = null;
    _renderedChannels = null;

    logger.info('[Preconnect audio] reset');
  }

  /// Disposes this buffer (alias for [reset]).
  Future<void> dispose() async {
    await reset();
    logger.info('[Preconnect audio] disposed');
  }

  /// Sends the currently buffered audio to one or more agent identities.
  ///
  /// This is a one shot operation.
  /// Repeated calls are ignored after the buffer has been sent.
  ///
  /// The stream is written to [topic] (default: [dataTopic]) and includes
  /// attributes that help the agent interpret the raw audio payload.
  Future<void> sendAudioData({
    required List<String> agents,
    String topic = dataTopic,
  }) async {
    if (_isBufferSent) return;
    final owner = _recordingOwner;
    if (owner == null || agents.isEmpty) return;

    final sampleRate = _renderedSampleRate;
    final rawChannels = _renderedChannels ?? 1;
    final channels = rawChannels > 0 ? rawChannels : 1;
    if (sampleRate == null) {
      logger.severe('[Preconnect audio] renderedSampleRate is null');
      return;
    }
    if (rawChannels <= 0) {
      logger.warning('[Preconnect audio] Invalid rendered channels: $rawChannels. Falling back to mono.');
    }

    // Wait for local track published event
    final localTrackPublishedEvent = await _localTrackPublishedEvent;
    if (!identical(_recordingOwner, owner) || _isBufferSent) return;
    logger.info('[Preconnect audio] localTrackPublishedEvent: $localTrackPublishedEvent');

    final localTrackSid = localTrackPublishedEvent?.publication.track?.sid;
    if (localTrackSid == null) {
      logger.severe('[Preconnect audio] localTrackPublishedEvent is null');
      return;
    }

    logger.info('[Preconnect audio] sending audio data to ${agents.map((e) => e).join(', ')} agent(s)');

    final data = _buffer.takeBytes();
    logger.info('[Preconnect audio] data.length: ${data.length}, bytes.length: ${_buffer.length}');

    _isBufferSent = true;

    final streamOptions = StreamBytesOptions(
      topic: topic,
      attributes: {
        'sampleRate': sampleRate.toString(),
        'channels': channels.toString(),
        'commonFormat': 'int16',
        'trackId': localTrackSid,
      },
      totalSize: data.length,
      destinationIdentities: agents,
    );

    logger.info('[Preconnect audio] streamOptions: $streamOptions');

    final writer = await _room.localParticipant!.streamBytes(streamOptions);
    try {
      if (!identical(_recordingOwner, owner)) return;
      await writer.write(data);
    } finally {
      await writer.close();
    }

    // Compute seconds of audio data sent
    final int bytesPerSample = 2; // 16-bit audio
    final int bytesPerFrame = bytesPerSample * channels;
    final int totalFrames = data.length ~/ bytesPerFrame;
    final double secondsOfAudio = totalFrames / sampleRate;

    logger.info(
      '[Preconnect audio] sent ${(data.length / 1024).toStringAsFixed(1)}KB of audio (${secondsOfAudio.toStringAsFixed(2)} seconds) to ${agents} agent(s)',
    );
  }

  /// Updates the callback invoked when pre-connect audio fails.
  void setErrorHandler(PreConnectOnError? onError) {
    _onError = onError;
  }

  /// Invokes the app-provided error callback without letting a throwing
  /// callback derail the failure path it is called from: cleanup must still
  /// run and the original error must stay the one callers see.
  void _notifyError(Object error) {
    try {
      _onError?.call(error);
    } catch (callbackError) {
      logger.warning('[Preconnect audio] onError callback threw: $callbackError');
    }
  }
}
