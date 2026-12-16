---
livekit_client: minor
---

Add `RoomOptions.enableFlexFec`, enabled by default, which makes every subscribed video track request adaptive FlexFEC protection and keeps the protection requested for each track across full reconnects; when disabled, subscribed video does not negotiate `flexfec-03` and `RemoteTrackPublication.setFecProtection` is ignored.
