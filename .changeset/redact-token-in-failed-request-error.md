---
livekit_client: patch
---

On web, the access token is no longer exposed in the error of a failed connect. The validate request that follows a failed connect carries the token as a query parameter, and its error repeated that URL in SDK logs and in the exception thrown to the app. The token is now masked there, as in the signalling URL log
