---
livekit_client: minor
---

Emit `ParticipantPermissionsUpdatedEvent` for remote participants and only when the permissions actually change, so the initial permissions are no longer reported and should be read from `localParticipant.permissions` after connecting
