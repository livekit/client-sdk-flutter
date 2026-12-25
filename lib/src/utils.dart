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
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform;

import 'package:collection/collection.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import './proto/livekit_models.pb.dart' as lk_models;
import './proto/livekit_rtc.pb.dart' as lk_rtc;
import './support/native.dart';
import 'extensions.dart';
import 'livekit.dart';
import 'logger.dart';
import 'options.dart';
import 'support/platform.dart';
import 'track/local/video.dart';
import 'types/client_capability.dart';
import 'types/other.dart';
import 'types/priority.dart';
import 'types/video_dimensions.dart';
import 'types/video_encoding.dart';
import 'types/video_parameters.dart';

extension UriExt on Uri {
  @internal
  bool get isSecureScheme => ['https', 'wss'].contains(scheme);

  /// This URL with the `access_token` query parameter masked, for logging.
  ///
  /// On web the token travels in the query string because browsers cannot set headers on a
  /// WebSocket, so a URL logged verbatim carries a usable credential: anyone who can read the
  /// app's logs could join the room as that participant until the token expires. Only the token
  /// is masked, so the remaining parameters stay useful for debugging.
  @internal
  Uri get redactingAccessToken {
    if (!queryParameters.containsKey(_accessTokenParam)) return this;
    return replace(
      queryParameters: {
        ...queryParameters,
        _accessTokenParam: _redacted,
      },
    );
  }

  /// [text] with the `access_token` query parameter of this URL masked, in its plain and in its
  /// percent-encoded forms, for text that may repeat this URL. Returns [text] as it is when this
  /// URL has no token.
  @internal
  String redactingAccessTokenIn(String text) {
    final token = queryParameters[_accessTokenParam];
    if (token == null || token.isEmpty) return text;
    // The encoded forms go first, because the plain token can be the start of one of them.
    return [
      Uri.encodeQueryComponent(token),
      Uri.encodeComponent(token),
      token,
    ].fold(text, (masked, form) => masked.replaceAll(form, _redacted));
  }
}

const _accessTokenParam = 'access_token';
const _redacted = '<redacted>';

typedef RetryFuture<T> =
    Future<T> Function(
      int triesLeft,
      List<Object> errors,
    );
typedef RetryCondition =
    bool Function(
      int triesLeft,
      List<Object> errors,
    );

// Collection of state-less static methods
class Utils {
  // order of rids
  static final videoRids = ['q', 'h', 'f'];

  /// Returns a [Future] that will retry [future] while it throws
  /// for a maximum  of [tries] times with [delay] in between.
  /// If all the attempts throws, the future will throw a [List] of the
  /// thrown objects by the [future].
  static Future<T> retry<T>(
    RetryFuture<T> future, {

    /// number of total tries (first try + retries)
    int tries = 1,
    Duration delay = const Duration(seconds: 1),
    RetryCondition? retryCondition,
  }) async {
    final List<Object> errors = [];
    while (tries-- > 0) {
      try {
        return await future(tries, errors);
      } catch (error) {
        logger.fine('[Retry] Caught error ${error}...');
        errors.add(error);
        if (!(retryCondition?.call(tries, errors) ?? true)) break;
      }
      if (tries > 0) {
        logger.fine('[Retry] Waiting ${delay}...');
        await Future<dynamic>.delayed(delay);
      }
    }
    throw errors;
  }

  // DeviceInfoPlugin caches internally
  static final _deviceInfoPlugin = DeviceInfoPlugin();

  static lk_models.ClientInfo? _cachedClientInfo;

  /// The device and OS details do not change while the app runs, so they are read once. Callers get
  /// their own copy, which they may modify.
  static Future<lk_models.ClientInfo?> _clientInfo() async {
    final info = _cachedClientInfo ??= await _readClientInfo();
    return info?.deepCopy();
  }

  static Future<lk_models.ClientInfo?> _readClientInfo() async {
    if (!kIsWeb && lkPlatformIsTest()) {
      return lk_models.ClientInfo(
        os: 'test',
      );
    }
    switch (lkPlatform()) {
      case PlatformType.web:
        // The browser sends its User-Agent with the connect request, and the server fills os,
        // os_version, browser, browser_version and device_model from it, as it does for the JS
        // SDK. It only fills the fields that are empty, so none are set here.
        return null;

      case PlatformType.windows:
        // the connect must not fail on a registry read the SDK did not do before
        final info = await _deviceInfoPlugin.windowsInfo.then<WindowsDeviceInfo?>((i) => i).catchError((Object e) {
          logger.warning('could not read the Windows version: $e');
          return null;
        });
        return lk_models.ClientInfo(
          os: 'windows',
          // for example 10.0.26100, Windows 11 also reports major version 10
          osVersion: info == null ? null : '${info.majorVersion}.${info.minorVersion}.${info.buildNumber}',
        );

      case PlatformType.macOS:
        final info = await _deviceInfoPlugin.macOsInfo;

        /// [MacOsDeviceInfo.osRelease] returns Darwin version instead of macOS version
        /// So call native code to get os version
        final String? osVersionString = await Native.osVersionString();

        return lk_models.ClientInfo(
          os: 'macOS',
          osVersion: osVersionString,
          // Confirmed
          deviceModel: info.model,
        );

      case PlatformType.android:
        final info = await _deviceInfoPlugin.androidInfo;
        return lk_models.ClientInfo(
          os: 'android',
          osVersion: info.version.release,
          deviceModel: info.model,
        );

      case PlatformType.iOS:
        final info = await _deviceInfoPlugin.iosInfo;
        String? model = info.utsname.machine;
        if (['i386', 'x86_64', 'arm64'].contains(model)) {
          model = 'iOSSimulator,${model}';
        }
        return lk_models.ClientInfo(
          os: 'iOS',
          // Confirmed
          osVersion: info.systemVersion,
          deviceModel: model,
        );

      case PlatformType.linux:
        final info = await _deviceInfoPlugin.linuxInfo;
        return lk_models.ClientInfo(
          os: 'linux',
          osVersion: info.versionId,
          // machineId is a unique id of the installation, not a model, so it is not sent
        );

      default:
      // case PlatformType.fuchsia:
    }
    return null;
  }

  /// The SDK and the platform it runs on, for logs. On web the server reads the platform from
  /// the User-Agent, so this names the browser as the SDK detects it.
  @internal
  static Future<String> clientDescription() async {
    final String platform;
    if (kIsWeb) {
      final browserVersion = lkBrowserVersion();
      platform =
          'web, ${lkBrowser().name} ${browserVersion.major}.${browserVersion.minor} on ${defaultTargetPlatform.name}';
    } else {
      final info = await _clientInfo();
      platform = [
        info?.os,
        info?.osVersion,
        info?.deviceModel,
      ].whereType<String>().where((s) => s.isNotEmpty).join(' ');
    }
    return ['flutter ${LiveKitClient.version}', if (platform.isNotEmpty) platform].join(', ');
  }

  @internal
  static Future<Uri> buildV0Uri(
    String uriString, {
    required String token,
    required ConnectOptions connectOptions,
    required RoomOptions roomOptions,
    bool reconnect = false,
    bool validate = false,
    bool forceSecure = false,
    String? sid,
    lk_models.ReconnectReason? reconnectReason,
  }) async {
    final Uri uri = Uri.parse(uriString);

    final useSecure = uri.isSecureScheme || forceSecure;
    final httpScheme = useSecure ? 'https' : 'http';
    final wsScheme = useSecure ? 'wss' : 'ws';
    final lastSegments = validate ? ['rtc', 'validate'] : ['rtc'];

    final pathSegments = List<String>.from(uri.pathSegments);

    // strip path segment used for LiveKit if already exists
    pathSegments.removeWhere((e) => e.isEmpty);
    pathSegments.addAll(lastSegments);

    final clientInfo = await _clientInfo();
    final networkType = await getNetworkType();

    return uri.replace(
      scheme: validate ? httpScheme : wsScheme,
      pathSegments: pathSegments,
      queryParameters: <String, String>{
        if (kIsWeb) _accessTokenParam: token,
        'auto_subscribe': connectOptions.autoSubscribe ? '1' : '0',
        'adaptive_stream': roomOptions.adaptiveStream ? '1' : '0',
        if (reconnect) 'reconnect': '1',
        if (reconnect && reconnectReason != null) 'reconnect_reason': reconnectReason.value.toString(),
        if (reconnect && sid != null) 'sid': sid,
        'protocol': connectOptions.protocolVersion.toStringValue(),
        'client_protocol': connectOptions.clientProtocolVersion.toStringValue(),
        // Optional feature flags, negotiated per-peer independently of `client_protocol`. Omitted
        // entirely when empty (web), which peers read as "no optional features".
        if (ClientCapability.advertised.isNotEmpty)
          'capabilities': ClientCapability.advertised.map((c) => c.toWireName()).join(','),
        'sdk': 'flutter',
        'version': LiveKitClient.version,
        'network': networkType,
        // client info
        if (clientInfo != null) ...{
          if (clientInfo.hasOs()) 'os': clientInfo.os,
          if (clientInfo.hasOsVersion()) 'os_version': clientInfo.osVersion,
          if (clientInfo.hasDeviceModel()) 'device_model': clientInfo.deviceModel,
          if (clientInfo.hasBrowser()) 'browser': clientInfo.browser,
          if (clientInfo.hasBrowserVersion()) 'browser_version': clientInfo.browserVersion,
        },
      },
    );
  }

  @internal
  static Future<Uri> buildV1Uri(
    String uriString, {
    required String token,
    required ConnectOptions connectOptions,
    required RoomOptions roomOptions,
    bool reconnect = false,
    String? sid,
    lk_models.ReconnectReason? reconnectReason,
  }) async {
    final Uri uri = Uri.parse(uriString);

    final useSecure = uri.isSecureScheme;
    final wsScheme = useSecure ? 'wss' : 'ws';

    final pathSegments = List<String>.from(uri.pathSegments);
    pathSegments.removeWhere((e) => e.isEmpty);
    pathSegments.addAll(['rtc', 'v1']);

    final networkType = await getNetworkType();

    // Populate ClientInfo with the same fields that v0 sends as query params.
    // Other participants read client_protocol from it to pick RPC v1 or v2.
    final clientInfo = (await _clientInfo() ?? lk_models.ClientInfo())
      ..sdk = lk_models.ClientInfo_SDK.FLUTTER
      ..version = LiveKitClient.version
      ..protocol = int.tryParse(connectOptions.protocolVersion.toStringValue()) ?? 0
      ..clientProtocol = connectOptions.clientProtocolVersion.wireValue
      ..network = networkType
      // what v0 sends as the `capabilities` param
      ..capabilities.addAll(
        ClientCapability.advertised.map((c) => lk_models.ClientInfo_Capability.valueOf(c.wireValue)!),
      );

    final joinRequest = lk_rtc.JoinRequest(
      clientInfo: clientInfo,
      connectionSettings: lk_rtc.ConnectionSettings(
        autoSubscribe: connectOptions.autoSubscribe,
        adaptiveStream: roomOptions.adaptiveStream,
      ),
      reconnect: reconnect ? true : null,
      participantSid: reconnect ? sid : null,
      reconnectReason: reconnect ? reconnectReason : null,
    );

    final wrappedJoinRequest = lk_rtc.WrappedJoinRequest(
      joinRequest: joinRequest.writeToBuffer(),
    );

    // the server decodes padded base64url (Go's base64.URLEncoding); standard base64's
    // `+` and `/` survive query encoding unchanged and fail that decode with HTTP 400
    final joinRequestBase64 = base64Url.encode(wrappedJoinRequest.writeToBuffer());

    return uri.replace(
      scheme: wsScheme,
      pathSegments: pathSegments,
      queryParameters: <String, String>{
        // native clients authenticate with the Authorization header, as on /rtc,
        // so the token stays out of the URL; browsers cannot set that header
        if (kIsWeb) _accessTokenParam: token,
        'join_request': joinRequestBase64,
      },
    );
  }

  /// The HTTP validation counterpart of a v1 signal URL built by [buildV1Uri]:
  /// `wss://host/rtc/v1?…` → `https://host/rtc/v1/validate?…`. It keeps every
  /// query parameter, `join_request` included, because the server rejects a v1
  /// validate request without one (400) before it gets to the real reason.
  @internal
  static Uri buildV1ValidateUri(Uri rtcUri, {bool forceSecure = false}) {
    final useSecure = rtcUri.isSecureScheme || forceSecure;
    return rtcUri.replace(
      scheme: useSecure ? 'https' : 'http',
      pathSegments: [...rtcUri.pathSegments.where((e) => e.isNotEmpty), 'validate'],
    );
  }

  static List<VideoParameters> _presetsForDimensions({
    required bool isScreenShare,
    required VideoDimensions dimensions,
  }) {
    if (isScreenShare) {
      return VideoParametersPresets.allScreenShare;
    }

    final a = dimensions.aspect();
    if ((a - VideoDimensionsHelpers.aspect169).abs() < (a - VideoDimensionsHelpers.aspect43).abs()) {
      return VideoParametersPresets.all169;
    }

    return VideoParametersPresets.all43;
  }

  static List<VideoParameters> _computeDefaultScreenShareSimulcastParams({
    required VideoParameters original,
  }) {
    final originalEncoding = original.encoding!;
    const scale = 2.0;

    return [
      VideoParameters(
        dimensions: VideoDimensions(
          (original.dimensions.width / scale).floor(),
          (original.dimensions.height / scale).floor(),
        ),
        encoding: VideoEncoding(
          maxBitrate: math.max(
            150 * 1000,
            (originalEncoding.maxBitrate / math.pow(scale, 2)).floor(),
          ),
          maxFramerate: originalEncoding.maxFramerate,
          bitratePriority: originalEncoding.bitratePriority,
          networkPriority: originalEncoding.networkPriority,
        ),
      ),
    ];
  }

  static List<VideoParameters> _computeDefaultSimulcastParams({
    required bool isScreenShare,
    required VideoParameters original,
  }) {
    if (isScreenShare) {
      return _computeDefaultScreenShareSimulcastParams(original: original);
    }
    final a = original.dimensions.aspect();
    if ((a - VideoDimensionsHelpers.aspect169).abs() < (a - VideoDimensionsHelpers.aspect43).abs()) {
      return VideoParametersPresets.defaultSimulcast169;
    }

    return VideoParametersPresets.defaultSimulcast43;
  }

  static VideoEncoding _findAppropriateEncoding({
    required bool isScreenShare,
    required VideoDimensions dimensions,
    required List<VideoParameters> presets,
    String? codec,
    double? frameRate,
  }) {
    assert(presets.isNotEmpty, 'presets should not be empty');
    VideoEncoding result = presets.first.encoding!;

    // handle portrait by swapping dimensions
    final size = dimensions.max();

    for (final preset in presets) {
      result = preset.encoding!;
      // presets of the same size can differ in frame rate
      if (preset.dimensions.width >= size && preset.encoding!.maxFramerate >= (frameRate ?? 0)) break;
    }

    // presets are based on the assumption of vp8 as a codec
    // for other codecs we adjust the maxBitrate if no specific videoEncoding has been provided
    // users should override these with ones that are optimized for their use case
    // NOTE: SVC codec bitrates are inclusive of all scalability layers. while
    // bitrate for non-SVC codecs does not include other simulcast layers.
    if (codec != null) {
      switch (codec) {
        case 'av1':
          result = result.copyWith(maxBitrate: (result.maxBitrate * 0.7).toInt());
          break;
        case 'vp9':
          result = result.copyWith(maxBitrate: (result.maxBitrate * 0.85).toInt());
          break;
        default:
          break;
      }
    }

    return result;
  }

  @internal
  static List<rtc.RTCRtpEncoding> encodingsFromPresets(
    VideoDimensions dimensions, {
    required List<VideoParameters> presets,
  }) {
    final List<rtc.RTCRtpEncoding> result = [];
    presets.forEachIndexed((i, e) {
      if (i >= videoRids.length) {
        return;
      }
      final size = dimensions.max();
      final rid = videoRids[i];
      if (e.encoding != null) {
        result.add(
          e.encoding!.toRTCRtpEncoding(
            rid: rid,
            scaleResolutionDownBy: math.max(1, size / e.dimensions.max()),
          ),
        );
      }
    });
    return result;
  }

  @internal
  static List<VideoParameters> computeSimulcastPresets({
    required VideoDimensions dimensions,
    required VideoParameters original,
    required List<VideoParameters> requestedPresets,
    required bool isScreenShare,
  }) {
    final params =
        (requestedPresets.isNotEmpty
                ? requestedPresets
                : _computeDefaultSimulcastParams(isScreenShare: isScreenShare, original: original))
            .sorted();

    if (params.isEmpty) {
      return [original];
    }
    final lowPreset = params.first;
    final midPreset = params.length > 1 ? params[1] : null;

    final size = dimensions.max();
    if (size >= 960 && midPreset != null) {
      return [
        _clampSimulcastPreset(lowPreset, to: original, inDimensions: dimensions),
        _clampSimulcastPreset(midPreset, to: original, inDimensions: dimensions),
        original,
      ];
    }
    if (size >= 480) {
      return [
        _clampSimulcastPreset(lowPreset, to: original, inDimensions: dimensions),
        original,
      ];
    }
    return [original];
  }

  static VideoParameters _clampSimulcastPreset(
    VideoParameters preset, {
    required VideoParameters to,
    required VideoDimensions inDimensions,
  }) {
    final presetEncoding = preset.encoding;
    final topEncoding = to.encoding;
    if (presetEncoding == null || topEncoding == null) {
      return preset;
    }

    final rawScaleDownBy = inDimensions.max() / preset.dimensions.max();
    final clampedFramerate = math.min(presetEncoding.maxFramerate, topEncoding.maxFramerate);
    final clampedBitrate = rawScaleDownBy <= 1.0
        ? math.min(presetEncoding.maxBitrate, topEncoding.maxBitrate)
        : presetEncoding.maxBitrate;

    if (clampedFramerate == presetEncoding.maxFramerate && clampedBitrate == presetEncoding.maxBitrate) {
      return preset;
    }

    return VideoParameters(
      description: preset.description,
      dimensions: preset.dimensions,
      encoding: presetEncoding.copyWith(
        maxFramerate: clampedFramerate,
        maxBitrate: clampedBitrate,
      ),
    );
  }

  @internal
  static FutureOr<String> getNetworkType() async {
    if (!kIsWeb && lkPlatformIsTest()) {
      return 'wifi';
    }
    final connectivityResult = await (Connectivity().checkConnectivity());
    // wifi, wired, cellular, vpn, empty if not known
    String networkType = 'empty';
    if (connectivityResult.contains(ConnectivityResult.none)) {
      networkType = 'empty';
    } else if (connectivityResult.contains(ConnectivityResult.mobile)) {
      networkType = 'cellular';
    } else if (connectivityResult.contains(ConnectivityResult.wifi)) {
      networkType = 'wifi';
    } else if (connectivityResult.contains(ConnectivityResult.ethernet)) {
      networkType = 'wired';
    } else if (connectivityResult.contains(ConnectivityResult.bluetooth)) {
      networkType = 'bluetooth';
    } else if (connectivityResult.contains(ConnectivityResult.other)) {
      networkType = 'other';
    } else if (connectivityResult.contains(ConnectivityResult.vpn)) {
      networkType = 'vpn';
    }
    return networkType;
  }

  @internal
  static double findEvenScaleDownBy(
    VideoDimensions sourceDimensions,
    VideoDimensions targetDimensions,
  ) {
    bool isEven(int v) => v % 2 == 0;

    final sourceSize = sourceDimensions.max();
    final targetSize = targetDimensions.max();

    for (int i = 0; i <= 30; i++) {
      final scaleDownBy = sourceSize.toDouble() / (targetSize + i);
      // Internally, WebRTC casts directly to int without rounding.
      // https://github.com/webrtc-sdk/webrtc/blob/8c7139f8e6fa19ddf2c91510c177a19746e1ded3/media/engine/webrtc_video_engine.cc#L3676
      final scaledWidth = sourceDimensions.width ~/ scaleDownBy;
      final scaledHeight = sourceDimensions.height ~/ scaleDownBy;

      if (isEven(scaledWidth) && isEven(scaledHeight)) {
        return scaleDownBy;
      }
    }

    // couldn't find an even scale, just return original scale and hope it works.
    return sourceSize / targetSize;
  }

  @internal
  static List<rtc.RTCRtpEncoding>? computeVideoEncodings({
    required bool isScreenShare,
    VideoDimensions? dimensions,
    VideoPublishOptions? options,
    String? codec,
  }) {
    options ??= const VideoPublishOptions();

    VideoEncoding? videoEncoding = options.videoEncoding;

    if (isScreenShare) {
      videoEncoding = options.screenShareEncoding;
    }

    final scalabilityMode = options.scalabilityMode;

    if ((videoEncoding == null && !options.simulcast && scalabilityMode == null) || dimensions == null) {
      // don't set encoding when we are not simulcasting and user isn't restricting
      // encoding parameters
      return [rtc.RTCRtpEncoding()];
    }

    final presets = _presetsForDimensions(
      isScreenShare: isScreenShare,
      dimensions: dimensions,
    );

    if (videoEncoding == null) {
      // find the right encoding based on width/height
      videoEncoding = _findAppropriateEncoding(
        isScreenShare: isScreenShare,
        dimensions: dimensions,
        presets: presets,
        codec: codec,
      );

      logger.fine('using video encoding', videoEncoding);
    }

    final original = VideoParameters(
      dimensions: dimensions,
      encoding: videoEncoding,
    );

    if (scalabilityMode != null && isSVCCodec(options.videoCodec)) {
      logger.info('using svc with scalabilityMode ${scalabilityMode}');
      final List<rtc.RTCRtpEncoding> encodings = [];
      if (lkPlatformIs(PlatformType.web) &&
          (lkBrowser() == BrowserType.safari || lkBrowser() == BrowserType.chrome && lkBrowserVersion().major < 113)) {
        final sm = ScalabilityMode(scalabilityMode);
        for (var i = 0; i < sm.spatial; i += 1) {
          // in legacy SVC, scaleResolutionDownBy cannot be set
          encodings.add(
            rtc.RTCRtpEncoding(
              rid: videoRids[2 - i],
              maxBitrate: videoEncoding.maxBitrate ~/ math.pow(3, i),
              maxFramerate: original.encoding!.maxFramerate,
              priority: videoEncoding.bitratePriority?.toRtcpPriorityType() ?? rtc.RTCPriorityType.low,
              networkPriority: videoEncoding.networkPriority?.toRtcpPriorityType(),
            ),
          );
        }
      } else {
        encodings.add(videoEncoding.toRTCRtpEncoding());
      }
      encodings[0].scalabilityMode = scalabilityMode;
      logger.fine('encodings $encodings');
      return encodings;
    } else if (!options.simulcast) {
      // not using simulcast
      return [videoEncoding.toRTCRtpEncoding()];
    }

    // compute simulcast encodings
    final userParams = isScreenShare ? options.screenShareSimulcastLayers : options.videoSimulcastLayers;

    final computedParams = computeSimulcastPresets(
      dimensions: dimensions,
      original: original,
      requestedPresets: userParams,
      isScreenShare: isScreenShare,
    );

    return encodingsFromPresets(
      dimensions,
      presets: computedParams,
    );
  }

  /// The dimensions [track] is captured with, or the requested ones where the platform does not report them.
  @internal
  static VideoDimensions capturedDimensions(
    LocalVideoTrack track, {
    @visibleForTesting bool? readSettings,
  }) {
    final requested = track.currentOptions.params.dimensions;
    // getSettings() is only implemented for Web & Mobile
    if (!(readSettings ?? (kIsWeb || lkPlatformIsMobile()))) {
      return requested;
    }
    try {
      final settings = track.mediaStreamTrack.getSettings();
      final width = settings['width'];
      final height = settings['height'];
      if (width is int && width > 0 && height is int && height > 0) {
        return VideoDimensions(width, height);
      }
    } catch (_) {
      logger.warning('Failed to call `mediaStreamTrack.getSettings()`');
    }
    return requested;
  }

  @internal
  static List<rtc.RTCRtpEncoding>? computeTrackBackupEncodings(
    LocalVideoTrack track,
    BackupVideoCodec backupOpts, {
    required VideoDimensions dimensions,
  }) {
    final isScreenShare = track.source == TrackSource.screenShareVideo;

    var encoding = backupOpts.encoding;
    if (encoding == null && !backupOpts.simulcast) {
      // computeVideoEncodings leaves a single stream without an encoding
      // uncapped, but the backup promises one based on dimensions and codec.
      encoding = _findAppropriateEncoding(
        isScreenShare: isScreenShare,
        dimensions: dimensions,
        presets: _presetsForDimensions(isScreenShare: isScreenShare, dimensions: dimensions),
        codec: backupOpts.codec.toLowerCase(),
        // a screen share preset can be as slow as 5 fps, don't cap below the capture rate
        frameRate: isScreenShare
            ? track.currentOptions.maxFrameRate ??
                  (track.currentOptions.params.encoding?.maxFramerate ?? VideoParameters.defaultCaptureFrameRate)
                      .toDouble()
            : null,
      );
    }

    final opts = VideoPublishOptions(
      videoCodec: backupOpts.codec,
      videoEncoding: encoding,
      // computeVideoEncodings reads this one for a screen share
      screenShareEncoding: encoding,
      simulcast: backupOpts.simulcast,
    );
    final encodings = computeVideoEncodings(
      isScreenShare: isScreenShare,
      dimensions: dimensions,
      options: opts,
    );
    return encodings;
  }

  @internal
  static List<lk_models.VideoLayer> computeVideoLayers(
    VideoDimensions dimensions,
    List<rtc.RTCRtpEncoding>? encodings,
    bool isSVC,
  ) {
    // default to a single layer, HQ
    if (encodings == null) {
      return [
        lk_models.VideoLayer(
          quality: lk_models.VideoQuality.HIGH,
          width: dimensions.width,
          height: dimensions.height,
          bitrate: 0,
        ),
      ];
    }

    if (isSVC) {
      final sm = ScalabilityMode(encodings[0].scalabilityMode ?? 'L3T3_KEY');
      final List<lk_models.VideoLayer> layers = [];
      final maxBitrate = encodings[0].maxBitrate ?? 0;
      for (var i = 0; i < sm.spatial; i++) {
        layers.add(
          lk_models.VideoLayer(
            quality: lk_models.VideoQuality.valueOf(lk_models.VideoQuality.HIGH.value - i),
            width: (dimensions.width / math.pow(2, i)).floor(),
            height: (dimensions.height / math.pow(2, i)).floor(),
            bitrate: (maxBitrate / math.pow(3, i)).ceil(),
          ),
        );
      }
      return layers;
    }

    return encodings.map((e) {
      final scale = e.scaleResolutionDownBy ?? 1;
      var quality = videoQualityForRid(e.rid);
      if (quality == null && encodings.length == 1) {
        quality = lk_models.VideoQuality.HIGH;
      }
      return lk_models.VideoLayer(
        quality: quality,
        width: (dimensions.width.toDouble() / scale).floor(),
        height: (dimensions.height.toDouble() / scale).floor(),
        bitrate: e.maxBitrate ?? 0,
      );
    }).toList();
  }

  @internal
  static lk_models.VideoQuality? videoQualityForRid(String? rid) => {
    'f': lk_models.VideoQuality.HIGH,
    'h': lk_models.VideoQuality.MEDIUM,
    'q': lk_models.VideoQuality.LOW,
  }[rid];

  // makes a debounce func, with 1 param
  @internal
  static Function(T) createDebounceFunc<T>(
    Function(T) f, {
    Function(Function)? cancelFunc,
    required Duration wait,
  }) {
    Timer? t;
    return (p) {
      t?.cancel();
      t = Timer(wait, () {
        t = null;
        f(p);
      });
      // pass back the cancel method so we can cancel it when no longer needed
      cancelFunc?.call(t!.cancel);
    };
  }
}

const refreshSubscribedCodecAfterNewCodec = 5000;

bool isSVCCodec(String codec) => ['vp9', 'av1'].contains(codec.toLowerCase());

bool isVideoCodec(String codec) => ['vp8', 'vp9', 'av1', 'h264', 'h265'].contains(codec.toLowerCase());

bool isAV1Codec(String codec) => codec.toLowerCase() == 'av1';

/// Whether [codec] is being published as SVC-flavoured simulcast rather than as a single
/// SVC stream: an `L1T*` scalability mode with simulcast on means the encodings are
/// independent streams, not the spatial layers of one.
bool isSVCSimulcast(String codec, VideoPublishOptions? options) =>
    isSVCCodec(codec) && (options?.simulcast ?? false) && (options?.scalabilityMode?.startsWith('L1T') ?? false);

/// The publish target the `x-google-start-bitrate` hint is derived from, in bps.
///
/// A single SVC stream declares its whole budget on the first encoding, so that one value is
/// the target. Everything else — plain simulcast, and SVC published as simulcast — spreads
/// the budget across independent encodings, so the target is their sum. Taking only the first
/// encoding there would read the lowest simulcast layer (rids are ordered `q`, `h`, `f`) and
/// understate the target by roughly an order of magnitude.
@internal
int computeStartTargetBitrate(String codec, VideoPublishOptions? options, List<rtc.RTCRtpEncoding>? encodings) {
  if (encodings == null || encodings.isEmpty) {
    return 0;
  }
  if (isSVCCodec(codec) && !isSVCSimulcast(codec, options)) {
    return encodings.first.maxBitrate ?? 0;
  }
  return encodings.fold<int>(0, (sum, e) => sum + (e.maxBitrate ?? 0));
}

class ScalabilityMode {
  late num spatial;

  late num temporal;

  String? suffix;

  /// 'h' | '_KEY' | '_KEY_SHIFT';

  ScalabilityMode(String scalabilityMode) {
    final RegExp exp = RegExp(r'^L(\d)T(\d)(h|_KEY|_KEY_SHIFT){0,1}');
    final Iterable<RegExpMatch> matches = exp.allMatches(scalabilityMode);
    if (matches.isEmpty) {
      throw Exception('invalid scalability mode');
    }
    final results = matches.first.groups([1, 2, 3]);
    spatial = int.tryParse(results[0]!) as num;
    temporal = int.tryParse(results[1]!) as num;
    if (results.length > 2) {
      switch (results[2]) {
        case 'h':
        case '_KEY':
        case '_KEY_SHIFT':
          suffix = results[2];
      }
    }
  }

  @override
  String toString() {
    return 'L${spatial}T${temporal}${suffix ?? ''}';
  }
}

String mimeTypeToVideoCodecString(String mimeType) {
  if (!mimeType.contains('/') && mimeType.split('/').length != 2) {
    throw Exception('Invalid mimeType: $mimeType');
  }
  final codec = mimeType.split('/')[1].toLowerCase();
  if (!videoCodecs.contains(codec)) {
    logger.warning('Video codec not supported: $codec');
    return '';
  }
  return codec;
}

const defaultVideoCodec = 'vp8';
const separator = '|';

List<String> unpackStreamId(String packed) {
  final parts = packed.split(separator);
  if (parts.length > 1) {
    return [parts[0], packed.substring(parts[0].length + 1)];
  }
  return [packed, ''];
}

String? buildStreamId(PublishOptions options, TrackSource source) {
  if (options.stream == null) {
    return null;
  }
  var streamId = options.stream!;
  switch (source) {
    case TrackSource.unknown:
      break;
    case TrackSource.camera:
    case TrackSource.microphone:
    case TrackSource.screenShareVideo:
      streamId += 'screenshare_video';
    case TrackSource.screenShareAudio:
      streamId += 'screenshare_audio';
  }
  return streamId;
}

/// Compares two maps and returns the differences between them.
/// [left] a map to compare.
/// [right] a map to compare.
Map mapDiff(Map left, Map right) {
  final rightCopy = Map.of(right);
  final diff = {};

  left.forEach((leftKey, leftValue) {
    if (!right.containsKey(leftKey)) {
      diff[leftKey] = leftValue;
      return;
    }

    final rightValue = right[leftKey];

    switch ((leftValue, rightValue)) {
      case (Map(), Map()):
        diff[leftKey] = mapDiff(leftValue, rightValue);
        break;
      case (List(), List()):
        if (!const DeepCollectionEquality().equals(leftValue, rightValue)) {
          diff[leftKey] = rightValue;
        }
        break;
      case (_, _):
        if (leftValue != rightValue) {
          diff[leftKey] = rightValue;
        }
        break;
    }

    rightCopy.remove(leftKey);
  });

  return {...diff, ...rightCopy}..removeWhere((key, value) => (value is Map && value.isEmpty));
}

int compareVersions(String v1, String v2) {
  final parts1 = v1.split('.');
  final parts2 = v2.split('.');
  final k = math.min(parts1.length, parts2.length);
  for (var i = 0; i < k; ++i) {
    final p1 = int.parse(parts1[i]);
    final p2 = int.parse(parts2[i]);
    if (p1 > p2) return 1;
    if (p1 < p2) return -1;
    if (i == k - 1 && p1 == p2) return 0;
  }
  if (v1 == '' && v2 != '') {
    return -1;
  } else if (v2 == '') {
    return 1;
  }
  return parts1.length == parts2.length
      ? 0
      : parts1.length < parts2.length
      ? -1
      : 1;
}

List<Uint8List> splitUtf8(String s, int n) {
  if (n < 4) {
    throw Exception('n must be at least 4 due to utf8 encoding rules');
  }
  // adapted from https://stackoverflow.com/a/6043797
  final List<Uint8List> result = [];
  var encoded = utf8.encode(s);
  while (encoded.length > n) {
    var k = n;
    while (k > 0) {
      final byte = encoded[k];
      if ((byte & 0xc0) != 0x80) {
        break;
      }
      k--;
    }
    result.add(encoded.sublist(0, k));
    encoded = encoded.sublist(k);
  }
  if (encoded.isNotEmpty) {
    result.add(encoded);
  }
  return result;
}
