---
livekit_client: minor
---

Remove the Dart E2EE worker for web. Web apps no longer compile web/e2ee.worker.dart or serve e2ee.worker.dart.js, so drop that build step and file
