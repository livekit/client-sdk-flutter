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

import 'package:meta/meta.dart';

import '../logger.dart';
import '../options.dart';
import '../participant/local.dart';
import '../proto/livekit_models.pb.dart' as lk_models;
import '../proto/livekit_rtc.pb.dart' as lk_rtc;
import '../track/local/local.dart';
import '../track/local/video.dart';
import '../types/fec_protection.dart';
import '../types/other.dart';
import 'track_publication.dart';

/// A [TrackPublication] which belongs to the [LocalParticipant].
class LocalTrackPublication<T extends LocalTrack> extends TrackPublication<T> {
  /// The [LocalParticipant] this instance belongs to.
  @override
  final LocalParticipant participant;

  BackupVideoCodec? backupVideoCodec;

  LocalTrackPublication({
    required this.participant,
    required lk_models.TrackInfo info,
    required T track,
  }) : super(info: info, track: track) {
    // register dispose func
    onDispose(() async {
      // this object is responsible for disposing track
      await this.track?.dispose();
    });
  }

  /// Mute the track associated with this publication
  Future<void> mute({bool stopOnMute = true}) async => await track?.mute(stopOnMute: stopOnMute);

  /// Unmute the track associated with this publication
  Future<void> unmute({bool stopOnMute = true}) async => await track?.unmute(stopOnMute: stopOnMute);

  /// FlexFEC protection the senders of this video track apply, [FecProtection.disabled] for audio and in a room
  /// without [RoomOptions.enableFlexFec].
  FecProtection get fecProtection {
    final track = this.track;
    return track is LocalVideoTrack ? track.fecProtection : FecProtection.disabled;
  }

  /// Changes the FlexFEC protection this published video track sends, without renegotiation.
  ///
  /// The protection is kept in the track's publish options, so a republish after a full reconnect uses it. It has
  /// no effect on a simulcast track, which does not offer FlexFEC, nor on the web. In a room without
  /// [RoomOptions.enableFlexFec] this logs a warning and does nothing.
  ///
  /// Throws an [UnsupportedError] for a non-video track.
  Future<void> setFecProtection(FecProtection protection) async {
    final track = this.track;
    if (kind != TrackType.VIDEO || track is! LocalVideoTrack) {
      throw UnsupportedError('FEC protection is only supported for video tracks');
    }
    if (!participant.room.roomOptions.enableFlexFec) {
      logger.warning('Ignoring FEC protection $protection for track $sid: FlexFEC is disabled in the room options');
      return;
    }
    final options = track.lastPublishOptions ?? participant.room.roomOptions.defaultVideoPublishOptions;
    track.lastPublishOptions = options.copyWith(fecProtection: protection);
    await track.setFecProtection(protection);
  }

  @internal
  lk_rtc.TrackPublishedResponse toPBTrackPublishedResponse() => lk_rtc.TrackPublishedResponse(
    cid: track?.mediaStreamTrack.id,
    track: latestInfo,
  );
}
