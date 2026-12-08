---
livekit_client: patch
---

Stop the transceivers of a track when you unpublish it, so its encoder is freed instead of kept until the room disconnects and every publish no longer adds to the connection. This needs a server with protocol 19 or higher. With an older server the transceivers stay inactive as before.
