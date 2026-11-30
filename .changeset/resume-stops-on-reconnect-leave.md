---
livekit_client: patch
---

A resume no longer waits out its timeout of up to 10 seconds when the server asks for a full reconnect: the wait for the reconnect response, the primary peer connection or the publisher's ICE restart now ends on the request and the full reconnect follows
