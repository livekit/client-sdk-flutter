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

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../proto/livekit_rtc.pb.dart' as lk_rtc;

/// How the amount of FlexFEC repair packets is derived.
enum FecProtectionMode {
  /// No repair packets.
  disabled,

  /// Repair packets follow the observed packet loss. The level is ignored.
  adaptive,

  /// A constant amount of repair packets at the given level, regardless of packet loss.
  fixed,

  /// Repair packets rise with packet loss but never drop below the given level.
  minimum,
}

/// Amount of FlexFEC repair packets relative to media packets.
///
/// Ratios are requests rather than caps: repair packets are rounded up to whole
/// packets per frame, so frames that span only a few packets get proportionally
/// more overhead.
enum FecProtectionLevel {
  /// About one repair packet per 6.7 media packets (ratio 0.15).
  low,

  /// One repair packet per 4 media packets (ratio 0.25).
  medium,

  /// About one repair packet per 2.9 media packets (ratio 0.35).
  high,
}

/// FlexFEC protection for a video track.
///
/// The same setting controls both legs:
/// - Subscribing: the protection the server adds towards this client, see
///   [RemoteTrackPublication.setFecProtection].
/// - Publishing: the protection this client adds towards the server, see
///   [VideoPublishOptions.fecProtection] and [LocalTrackPublication.setFecProtection].
///
/// Both are adaptive by default and follow [RoomOptions.enableFlexFec].
@immutable
class FecProtection {
  /// How the amount of repair packets is derived.
  final FecProtectionMode mode;

  /// Used by [FecProtectionMode.fixed] and [FecProtectionMode.minimum]; ignored otherwise.
  final FecProtectionLevel level;

  const FecProtection._(this.mode, this.level);

  /// No repair packets. This is the default.
  static const disabled = FecProtection._(FecProtectionMode.disabled, FecProtectionLevel.low);

  /// Repair packets that follow the observed packet loss.
  static const adaptive = FecProtection._(FecProtectionMode.adaptive, FecProtectionLevel.low);

  /// A constant amount of repair packets at [level].
  const FecProtection.fixed(FecProtectionLevel level) : this._(FecProtectionMode.fixed, level);

  /// Adaptive repair packets that never drop below [level].
  const FecProtection.minimum(FecProtectionLevel level) : this._(FecProtectionMode.minimum, level);

  @override
  bool operator ==(Object other) => other is FecProtection && other.mode == mode && other.level == level;

  @override
  int get hashCode => Object.hash(mode, level);

  @override
  String toString() => 'FecProtection(mode: ${mode.name}, level: ${level.name})';
}

/// Conversion to the signal protocol type; not exported from the package.
@internal
extension FecProtectionPBExt on FecProtection {
  lk_rtc.FECProtection toPBType() => lk_rtc.FECProtection(
    mode: switch (mode) {
      FecProtectionMode.disabled => lk_rtc.FECProtectionMode.FEC_MODE_DISABLED,
      FecProtectionMode.adaptive => lk_rtc.FECProtectionMode.FEC_MODE_ADAPTIVE,
      FecProtectionMode.fixed => lk_rtc.FECProtectionMode.FEC_MODE_FIXED,
      FecProtectionMode.minimum => lk_rtc.FECProtectionMode.FEC_MODE_MINIMUM,
    },
    level: switch (level) {
      FecProtectionLevel.low => lk_rtc.FECProtectionLevel.FEC_LEVEL_LOW,
      FecProtectionLevel.medium => lk_rtc.FECProtectionLevel.FEC_LEVEL_MEDIUM,
      FecProtectionLevel.high => lk_rtc.FECProtectionLevel.FEC_LEVEL_HIGH,
    },
  );
}

/// Conversion to the flutter_webrtc sender type; not exported from the package.
@internal
extension FecProtectionRTCExt on FecProtection {
  /// The sender policy for this protection. Levels map to the same ratios the server uses for subscribers.
  rtc.RTCRtpFecProtection toRTCType() => switch (mode) {
    FecProtectionMode.disabled => const rtc.RTCRtpFecProtection(mode: rtc.RTCFecProtectionMode.disabled),
    FecProtectionMode.adaptive => const rtc.RTCRtpFecProtection(mode: rtc.RTCFecProtectionMode.adaptive),
    FecProtectionMode.fixed => rtc.RTCRtpFecProtection(
      mode: rtc.RTCFecProtectionMode.fixed,
      protectionFactor: level.protectionFactor,
    ),
    FecProtectionMode.minimum => rtc.RTCRtpFecProtection(
      mode: rtc.RTCFecProtectionMode.minimum,
      protectionFactor: level.protectionFactor,
    ),
  };
}

/// Repair packets per media packet for each level; not exported from the package.
@internal
extension FecProtectionLevelRTCExt on FecProtectionLevel {
  /// Repair packets per media packet, matching the levels the server uses for subscribers.
  double get protectionFactor => switch (this) {
    FecProtectionLevel.low => 0.15,
    FecProtectionLevel.medium => 0.25,
    FecProtectionLevel.high => 0.35,
  };
}
