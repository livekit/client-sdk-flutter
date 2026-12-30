---
livekit_client: patch
---

Release owned E2EE cryptors on room teardown, preserve encryption preferences on rejoin, prevent cancelled encrypted joins from retrying without E2EE, and prevent stale pre-connect cleanup from resetting a replacement recording. Keep room teardown independent of pending microphone permission and dispose tracks acquired after cancellation. Release unpublished microphone tracks on reset and retain participant-owned publications. Keep live microphone publication independent from the buffering readiness deadline and contain expected room teardown cancellation.
