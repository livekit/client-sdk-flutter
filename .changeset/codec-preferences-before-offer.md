---
livekit_client: patch
---

Apply video codec preferences before any offer can include the new transceiver, so a publish that races another negotiation keeps its preferred codec.
