---
livekit_client: minor
---

Align participant info events with the JS and Rust SDKs: clearing metadata now emits `ParticipantMetadataUpdatedEvent`, a removed attribute is reported as an empty string, and participants no longer emit metadata or attributes events for the values they join with
