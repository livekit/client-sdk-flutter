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

import '../../e2ee/events.dart';
import '../../proto/livekit_models.pb.dart' as lk_models;
import '../../types/other.dart';
import 'room_backend.dart';

/// Receives what a [RoomBackend] reports. Called synchronously, in the order
/// things happened. [Room] queues the events and applies them one at a time.
typedef RoomBackendSink = void Function(RoomBackendEvent event);

/// Something a [RoomBackend] reports about its session.
@internal
sealed class RoomBackendEvent {
  const RoomBackendEvent();
}

/// A participant's info changed, local or remote. An unknown remote identity
/// is a new participant.
@internal
final class ParticipantInfoChanged extends RoomBackendEvent {
  final lk_models.ParticipantInfo info;
  const ParticipantInfoChanged(this.info);
}

@internal
final class ParticipantLeft extends RoomBackendEvent {
  final ParticipantIdentity identity;
  const ParticipantLeft(this.identity);
}

@internal
final class RemoteTrackSubscribed extends RoomBackendEvent {
  final ParticipantIdentity participantIdentity;
  final TrackSid trackSid;
  final rtc.MediaStreamTrack track;
  final rtc.MediaStream stream;
  const RemoteTrackSubscribed({
    required this.participantIdentity,
    required this.trackSid,
    required this.track,
    required this.stream,
  });
}

@internal
final class RemoteTrackUnsubscribed extends RoomBackendEvent {
  final ParticipantIdentity participantIdentity;
  final TrackSid trackSid;
  const RemoteTrackUnsubscribed({required this.participantIdentity, required this.trackSid});
}

/// Whether the local participant may subscribe to a remote track changed,
/// the publisher's subscription permissions decide.
@internal
final class RemoteTrackSubscriptionAllowedChanged extends RoomBackendEvent {
  final ParticipantIdentity participantIdentity;
  final TrackSid trackSid;
  final bool allowed;
  const RemoteTrackSubscriptionAllowedChanged({
    required this.participantIdentity,
    required this.trackSid,
    required this.allowed,
  });
}

/// The full list of active speakers. Anyone missing stopped speaking.
@internal
final class ActiveSpeakersChanged extends RoomBackendEvent {
  final List<RoomBackendSpeaker> speakers;
  const ActiveSpeakersChanged(this.speakers);
}

@internal
final class RoomInfoChanged extends RoomBackendEvent {
  final lk_models.Room info;
  const RoomInfoChanged(this.info);
}

@internal
final class DataPacketReceived extends RoomBackendEvent {
  /// Empty when the server sent it.
  final ParticipantIdentity participantIdentity;
  final List<int> payload;
  final String? topic;
  const DataPacketReceived({required this.participantIdentity, required this.payload, this.topic});
}

/// livekit-client published a local track again under a new sid, after a full
/// reconnect.
@internal
final class LocalTrackRepublished extends RoomBackendEvent {
  final TrackSid previousSid;
  final lk_models.TrackInfo info;
  const LocalTrackRepublished({required this.previousSid, required this.info});
}

/// A signal only reconnect started, media keeps flowing.
/// The encryption state of a participant's tracks. The backend reports it per
/// participant, Room reports it for each of the participant's publications.
@internal
final class EncryptionStateChanged extends RoomBackendEvent {
  final ParticipantIdentity participantIdentity;
  final E2EEState state;
  const EncryptionStateChanged({required this.participantIdentity, required this.state});
}

@internal
final class SessionResuming extends RoomBackendEvent {
  const SessionResuming();
}

@internal
final class SessionReconnecting extends RoomBackendEvent {
  const SessionReconnecting();
}

@internal
final class SessionReconnected extends RoomBackendEvent {
  const SessionReconnected();
}

/// The session ended without [RoomBackend.disconnect] being called.
@internal
final class SessionEnded extends RoomBackendEvent {
  final DisconnectReason reason;
  const SessionEnded(this.reason);
}

/// One entry per active speaker.
@internal
class RoomBackendSpeaker {
  final String sid;
  final double level;

  const RoomBackendSpeaker({required this.sid, required this.level});
}
