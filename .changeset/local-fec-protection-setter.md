---
livekit_client: minor
---

Add `LocalTrackPublication.setFecProtection` to change the FlexFEC protection of a published video track without renegotiation, kept when the track is republished after a full reconnect, and stop offering `flexfec-03` from published video tracks when `RoomOptions.enableFlexFec` is disabled.
