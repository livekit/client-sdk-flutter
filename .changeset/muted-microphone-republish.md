---
livekit_client: patch
---

Republish a microphone muted with `stopAudioCaptureOnMute` after a full reconnect, and start its capture again when it is unmuted. Rooms with end-to-end encryption keep the previous behavior: their muted microphone is republished with its track attached, because the frame cryptor is only set up when the track is published.
