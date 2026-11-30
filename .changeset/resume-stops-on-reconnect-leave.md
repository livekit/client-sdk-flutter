---
livekit_client: patch
---

A resume now ends as soon as the server asks for a full reconnect or the signal connection drops, instead of waiting out a timeout of up to 10 seconds, and a resume the server gave up on is no longer reported as reconnected before the full reconnect
