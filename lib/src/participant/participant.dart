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

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import '../core/room.dart';
import '../e2ee/options.dart';
import '../events.dart';
import '../extensions.dart';
import '../logger.dart';
import '../managers/event.dart';
import '../proto/livekit_models.pb.dart' as lk_models;
import '../publication/track_publication.dart';
import '../support/disposable.dart';
import '../types/attribute_change.dart';
import '../types/client_capability.dart';
import '../types/other.dart';
import '../types/participant_permissions.dart';
import '../types/participant_state.dart';

/// Represents a Participant in the room, notifies changes via delegates as
/// well as ChangeNotifier/providers.
/// A change notification is triggered when
/// - speaking status changed
/// - mute status changed
/// - added/removed subscribed tracks
/// - metadata changed

/// Base for [RemoteParticipant] and [LocalParticipant],
/// can not be instantiated directly.
abstract class Participant<T extends TrackPublication> extends DisposableChangeNotifier
    with EventsEmittable<ParticipantEvent> {
  /// Reference to [Room]
  @internal
  final Room room;

  /// Map of track sid => published track
  final Map<String, T> trackPublications = {};

  /// Audio level between 0-1, 1 being the loudest.
  double audioLevel = 0;

  /// Server assigned unique id.
  String sid;

  /// User-assigned identity.
  String identity;

  /// Name of the participant (readonly).
  String get name => _name;
  String _name;

  /// Client-assigned metadata, opaque to livekit.
  String? metadata;

  /// kind of [Participant]
  ParticipantKind get kind => _kind;
  ParticipantKind _kind = ParticipantKind.STANDARD;

  /// When the participant had last spoken.
  DateTime? lastSpokeAt;

  lk_models.ParticipantInfo? _participantInfo;
  bool _isSpeaking = false;

  /// Connection quality between the [Participant] and the server.
  ConnectionQuality _connectionQuality = ConnectionQuality.unknown;

  ParticipantPermissions _permissions = const ParticipantPermissions();
  ParticipantPermissions get permissions => _permissions;

  /// Attributes associated with the participant
  UnmodifiableMapView<String, String> get attributes => UnmodifiableMapView(_attributes);
  Map<String, String> _attributes = {};

  // Participant state
  ParticipantState get state => _state;
  ParticipantState _state = ParticipantState.unknown;

  /// when the participant joined the room
  DateTime get joinedAt {
    final pi = _participantInfo;
    if (pi != null) {
      return DateTime.fromMillisecondsSinceEpoch(pi.joinedAt.toInt() * 1000, isUtc: true);
    }
    return DateTime.timestamp();
  }

  /// Client-to-client protocol version this participant supports, as advertised in
  /// `ParticipantInfo.clientProtocol`. Drives the caller- and handler-side decision
  /// between RPC v1 packets and RPC v2 data streams. Absent / older-client values
  /// resolve to [ClientProtocolVersion.v0]; future values clamp to the highest
  /// supported version.
  ClientProtocolVersion get clientProtocol => ClientProtocolVersion.fromIntValue(_participantInfo?.clientProtocol);

  /// Optional feature capabilities this participant advertises, mirrored by the server from its
  /// `ClientInfo`. Consulted by the data-stream send path to decide per-recipient eligibility for
  /// v2 features such as deflate-raw compression.
  ///
  /// The protocol's `CAP_UNUSED` placeholder and any value newer than this SDK are omitted.
  List<ClientCapability> get capabilities => [
    for (final value in _participantInfo?.capabilities ?? const <lk_models.ClientInfo_Capability>[])
      ?ClientCapability.fromProto(value),
  ];

  /// if [Participant] is currently speaking.
  bool get isSpeaking => _isSpeaking;

  /// true if [Participant] is publishing an [AudioTrack] and is muted.
  bool get isMuted => audioTrackPublications.firstOrNull?.muted ?? true;

  /// true if this [Participant] has more than 1 [AudioTrack].
  bool get hasAudio => audioTrackPublications.isNotEmpty;

  /// true if this [Participant] has more than 1 [VideoTrack].
  bool get hasVideo => videoTrackPublications.isNotEmpty;

  /// Connection quality between the [Participant] and the Server.
  ConnectionQuality get connectionQuality => _connectionQuality;

  // Must be implemented by child class.
  List<T> get videoTrackPublications;

  // Must be implemented by child class.
  List<T> get audioTrackPublications;

  EncryptionType get firstTrackEncryptionType {
    if (hasAudio) {
      return audioTrackPublications.first.encryptionType;
    } else if (hasVideo) {
      return videoTrackPublications.first.encryptionType;
    } else {
      return EncryptionType.kNone;
    }
  }

  bool get isEncrypted => [
    ...audioTrackPublications,
    ...videoTrackPublications,
  ].every((track) => track.encryptionType != EncryptionType.kNone);

  @internal
  bool get hasInfo => _participantInfo != null;

  @internal
  Participant({
    required this.room,
    required this.sid,
    required this.identity,
    required String name,
  }) : _name = name {
    // Any event emitted will trigger ChangeNotifier
    events.listen((event) {
      logger.finer('[ParticipantEvent] $event, will notifyListeners()');
      notifyListeners();
    });

    onDispose(() async {
      await events.dispose();
    });
  }

  @internal
  set isSpeaking(bool speaking) {
    if (_isSpeaking == speaking) {
      return;
    }
    _isSpeaking = speaking;
    if (speaking) {
      lastSpokeAt = DateTime.timestamp();
    }

    events.emit(
      SpeakingChangedEvent(
        participant: this,
        speaking: speaking,
      ),
    );
  }

  void _setMetadata(String md, {required bool notify}) {
    // The server sends an empty string when there is no metadata, so clearing
    // it is a change too. The field keeps null for no metadata.
    // Compare against the last server value, not the public metadata field,
    // which apps can write to. This runs before _participantInfo is replaced.
    final changed = (_participantInfo?.metadata ?? '') != md;
    metadata = md.isEmpty ? null : md;
    if (changed && notify) {
      [events, room.events].emit(
        ParticipantMetadataUpdatedEvent(
          participant: this,
          metadata: md,
        ),
      );
    }
  }

  void _setParticipantState(ParticipantState state, {required bool notify}) {
    final didChange = _state != state;
    _state = state;
    if (didChange && notify) {
      [events, room.events].emit(
        ParticipantStateUpdatedEvent(
          participant: this,
          state: state,
        ),
      );
    }
  }

  void _setAttributes(Map<String, String> attrs, {required bool notify}) {
    final previous = _attributes;
    _attributes = attrs;
    if (!notify) return;
    final changes = diffAttributes(previous, attrs);
    if (changes.isNotEmpty) {
      [events, room.events].emit(
        ParticipantAttributesChanged(
          participant: this,
          attributes: changes.toAttributeValues(),
        ),
      );
    }
  }

  /// Emits [ParticipantStateUpdatedEvent] for the state the participant was
  /// built with. Listeners such as the pre-connect audio buffer wait for an
  /// agent to become active, including one that joined already active.
  @internal
  void emitInitialState() {
    if (_state == ParticipantState.unknown) return;
    [events, room.events].emit(
      ParticipantStateUpdatedEvent(
        participant: this,
        state: _state,
      ),
    );
  }

  @internal
  void updateConnectionQuality(ConnectionQuality quality) {
    if (_connectionQuality == quality) return;
    _connectionQuality = quality;
    [events, room.events].emit(
      ParticipantConnectionQualityUpdatedEvent(
        participant: this,
        connectionQuality: _connectionQuality,
      ),
    );
  }

  /// Applies [info] from the server.
  ///
  /// With [notify] false, the name, metadata, attributes, permissions and
  /// state are applied without change events. Use it while building a
  /// participant, since its initial values are not changes. The room reports
  /// the initial state with [emitInitialState] once the participant is
  /// registered.
  @internal
  Future<bool> updateFromInfo(lk_models.ParticipantInfo info, {bool notify = true}) async {
    logger.fine('${runtimeType}.updateFromInfo(info: $info)');
    if (_participantInfo != null && _participantInfo!.sid == info.sid && _participantInfo!.version > info.version) {
      // Ignore out-of-order updates.
      return false;
    }

    identity = info.identity;
    sid = info.sid;
    _kind = info.kind.toLKType();

    updateName(info.name, notify: notify);
    _setMetadata(info.metadata, notify: notify);
    _setAttributes(info.attributes, notify: notify);
    _participantInfo = info;
    setPermissions(info.permission.toLKType(), notify: notify);
    _setParticipantState(info.state.toLKType(), notify: notify);

    return true;
  }

  @internal
  // returns oldValue (if updated)
  ParticipantPermissions? setPermissions(ParticipantPermissions newValue, {bool notify = true}) {
    if (_permissions == newValue) return null;
    final oldValue = _permissions;
    _permissions = newValue;
    if (notify) {
      [events, room.events].emit(
        ParticipantPermissionsUpdatedEvent(
          participant: this,
          permissions: newValue,
          oldPermissions: oldValue,
        ),
      );
    }
    return oldValue;
  }

  @internal
  void updateName(String name, {bool notify = true}) {
    if (_name == name) return;
    _name = name;
    if (!notify) return;
    [events, room.events].emit(
      ParticipantNameUpdatedEvent(
        participant: this,
        name: name,
      ),
    );
  }

  @internal
  void addTrackPublication(T pub) {
    pub.track?.sid = pub.sid;
    trackPublications[pub.sid] = pub;
  }

  /// get a [TrackPublication] by its sid.
  /// returns null when not found.
  T? getTrackPublicationBySid(String sid) {
    final pub = trackPublications[sid];
    if (pub is T) return pub;
    return null;
  }

  /// get a [TrackPublication] by its name.
  /// returns null when not found.
  T? getTrackPublicationByName(String name) {
    for (final pub in trackPublications.values) {
      if (pub.name == name) {
        return pub;
      }
    }
    return null;
  }

  /// get all [TrackPublication]s.
  List<T> getTrackPublications() {
    return trackPublications.values.toList();
  }

  /// Tries to find a [TrackPublication] by its [TrackSource]. Otherwise, will
  /// return a compatible type of [TrackPublication] for the [TrackSource] specified.
  /// returns null when not found.
  T? getTrackPublicationBySource(TrackSource source) {
    if (source == TrackSource.unknown) return null;
    // try to find by source
    final result = trackPublications.values.firstWhereOrNull((e) => e.source == source);
    if (result != null) return result;
    // try to find by compatibility
    return trackPublications.values
        .where((e) => e.source == TrackSource.unknown)
        .firstWhereOrNull(
          (e) =>
              (source == TrackSource.microphone && e.kind == TrackType.AUDIO) ||
              (source == TrackSource.camera && e.kind == TrackType.VIDEO) ||
              (source == TrackSource.screenShareVideo && e.kind == TrackType.VIDEO) ||
              (source == TrackSource.screenShareAudio && e.kind == TrackType.AUDIO),
        );
  }

  /// Convenience property to check whether [TrackSource.camera] is published or not.
  bool isCameraEnabled() {
    return !(getTrackPublicationBySource(TrackSource.camera)?.muted ?? true);
  }

  /// Convenience property to check whether [TrackSource.microphone] is published or not.
  bool isMicrophoneEnabled() {
    return !(getTrackPublicationBySource(TrackSource.microphone)?.muted ?? true);
  }

  /// Convenience property to check whether [TrackSource.screenShareVideo] is published or not.
  bool isScreenShareEnabled() {
    return !(getTrackPublicationBySource(TrackSource.screenShareVideo)?.muted ?? true);
  }

  /// Convenience property to check whether [TrackSource.screenShareAudio] is published or not.
  bool isScreenShareAudioEnabled() {
    return !(getTrackPublicationBySource(TrackSource.screenShareAudio)?.muted ?? true);
  }

  /// (Equality operator) [Participant.hashCode] is same as [sid.hashCode].
  @override
  int get hashCode => sid.hashCode;

  /// (Equality operator) [Participant] is considered equal when [sid]'s are equal.
  @override
  bool operator ==(Object other) => other is Participant && sid == other.sid;

  @override
  String toString() => '${runtimeType}(sid: ${sid}, identity: ${identity})';
}
