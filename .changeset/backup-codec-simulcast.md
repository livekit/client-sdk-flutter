---
livekit_client: patch
---

`BackupVideoCodec.simulcast` now only applies when the primary track uses simulcast, so the backup codec of a track published without simulcast is sent as a single stream.
