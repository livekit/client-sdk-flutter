---
livekit_client: patch
---

Fix comparisons that used object identity: an unchanged network state no longer counts as a connectivity change, and comparing a `MediaDevice` with another type returns false instead of throwing
