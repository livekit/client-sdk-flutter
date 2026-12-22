---
livekit_client: patch
---

Do not abort `SignalClient.connect` when `connectivity_plus` reports `ConnectivityResult.none`, avoiding false "no internet connection" failures on macOS `NWPathMonitor` restarts, cold starts, and VPN interfaces.
