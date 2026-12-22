---
livekit_client: patch
---

On native platforms, for an eligible `wss` server, `connect` sends the signal upgrade over the connection that `prepareConnection` opened, without a new TCP and TLS handshake
