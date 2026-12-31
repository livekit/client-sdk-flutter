---
livekit_client: minor
---

Align participant info events with the JS and Rust SDKs: clearing metadata emits `ParticipantMetadataUpdatedEvent`, a removed attribute is reported as an empty string, and the metadata, attributes and permissions a participant joins with are no longer reported as changes, so read them from the participant on `ParticipantConnectedEvent` or after connecting
