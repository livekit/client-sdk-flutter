---
livekit_client: patch
---

Start the full reconnect right away when the server asks for one while a resume is waiting for a peer connection or for the publisher's ICE restart, instead of after the 10 second timeout
