---
livekit_client: patch
---

Keep a publish's codec preference when a remote track arrives while the track is being published in single peer connection mode on Android. Reading a peer connection's transceivers there disposes the native transceivers handed out before, so the preference could fail to apply. A transceiver is now added and configured under the lock that also covers building an offer and applying a remote description, and a received track's mid is taken from its track event instead of the transceiver list.
