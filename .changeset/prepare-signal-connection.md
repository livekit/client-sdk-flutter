---
livekit_client: patch
---

On native platforms, `connect` sends the signal upgrade over the connection that `prepareConnection` opened, without a new TCP and TLS handshake
