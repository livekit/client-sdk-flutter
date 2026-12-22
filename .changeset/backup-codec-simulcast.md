---
livekit_client: patch
---

`BackupVideoCodec.simulcast` now only applies when the primary track uses simulcast, so the backup codec of a track published without simulcast is sent as a single stream. A single-stream backup without an `encoding` now gets bitrate and frame rate limits based on its captured dimensions, and `BackupVideoCodec.encoding` also applies to screen shares.
