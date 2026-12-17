---
livekit_client: patch
---

Stop a signal connection attempt that timed out and close the socket it opens late, so it cannot end the next connection with a duplicate identity disconnect
