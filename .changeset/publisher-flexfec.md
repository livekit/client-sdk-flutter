---
livekit_client: minor
---

Add `enableFlexFec` to `LiveKitClient.initialize` and `VideoPublishOptions.fecProtection` to send FlexFEC for a published video track without simulcast, with the same modes and levels as subscriber FEC protection; it defaults to disabled, and simulcast senders no longer offer `flexfec-03`.
