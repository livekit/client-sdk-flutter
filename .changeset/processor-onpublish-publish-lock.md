---
livekit_client: patch
---

Run `TrackProcessor.onPublish` after the track is published instead of inside the publish lock, so a slow processor cannot block publishing, unpublishing or muting
