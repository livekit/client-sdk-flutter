#!/usr/bin/env bash
# Copies the livekit-client ES module build and its E2EE worker into assets/js/
# for the web backend.
# Keep the version in sync with kBundledLiveKitJsVersion in
# lib/src/core/backend/js/livekit_js.dart.
set -euo pipefail

VERSION="${1:-2.26.2}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

(cd "$WORK" && npm pack "livekit-client@${VERSION}" --silent >/dev/null && tar xzf "livekit-client-${VERSION}.tgz")
mkdir -p "$ROOT/assets/js"
# The source map is not shipped, drop the reference so browsers don't request it.
sed '/^\/\/# sourceMappingURL=/d; s|//# sourceMappingURL=livekit-client.esm.mjs.map||' \
  "$WORK/package/dist/livekit-client.esm.mjs" >"$ROOT/assets/js/livekit-client.esm.js"
# The worker is started as a module worker. The .js name gets a JavaScript MIME
# type from every server.
sed '/^\/\/# sourceMappingURL=/d' \
  "$WORK/package/dist/livekit-client.e2ee.worker.mjs" >"$ROOT/assets/js/livekit-client.e2ee.worker.js"
cp "$WORK/package/LICENSE" "$ROOT/assets/js/LICENSE"
echo "livekit-client ${VERSION} -> assets/js/livekit-client.esm.js, assets/js/livekit-client.e2ee.worker.js"
