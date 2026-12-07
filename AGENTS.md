# LiveKit Flutter SDK

Flutter client SDK for LiveKit (`livekit_client` on pub.dev), built on top of `flutter_webrtc`. Supported platforms: iOS, Android, macOS, Windows, Linux, Web (including WASM).

## Commands

Requires Dart >= 3.10 / Flutter >= 3.38 (floor set by stable native assets support).

```sh
flutter pub get
flutter analyze                                          # static analysis
flutter test                                             # unit tests
dart format . --set-exit-if-changed                      # format (page width 120)
dart run import_sorter:main --no-comments --exit-if-changed  # import order (CI-enforced)
dart run scripts/check_version.dart                      # version consistency (CI-enforced)
dart run build_runner build                              # json_serializable codegen
make proto                                               # regen protobufs (needs ../protocol checkout)
dart compile js ./web/e2ee.worker.dart -o ./example/web/e2ee.worker.dart.js  # E2EE web worker
```

CI (`build.yaml`) runs all of the above plus example-app builds for every platform including web/WASM.

## Repo layout

- `lib/livekit_client.dart` — public API surface; implementation lives in `lib/src/`.
- `lib/src/core/` — `Room`, `Engine`, `SignalClient`, `Transport`; `lib/src/participant/`, `lib/src/track/`, `lib/src/publication/` — participants, tracks, publications; `lib/src/events.dart` + `lib/src/managers/event.dart` — event system.
- `lib/src/proto/` — protoc-generated code (from the sibling `protocol` repo); excluded from analysis/format, never edit by hand. Same goes for `*.g.dart` files (json_serializable output in `lib/src/json/` and `lib/src/token_source/`).
- `lib/src/e2ee/` + top-level `web/` — E2EE. On web, `Room` encrypts through livekit-client and its bundled worker (see the web backend section), it no longer uses the Dart worker `web/e2ee.worker.dart`.
- `example/` — example app, built for all platforms in CI.
- `test/` — unit tests with mock infrastructure in `test/mock/` (mock peer connection, data channel, websocket; `e2e_container.dart` for room-level tests).
- Platform code in `android/`, `ios/`, `macos/`, `windows/`, `linux/`, `shared_cpp/`, `shared_swift/`.

Web/native divergence is handled with conditional imports (e.g. `track/processor_native.dart` vs `processor_web.dart`) — new platform-specific code should follow that pattern.

## The Rust core (`livekit_ffi`)

`lib/src/ffi/` wraps `livekit_ffi`, a Dart package generated from the `livekit-ffi` crate in the sibling `rust-sdks` repo. It reaches Rust through Dart's Native Assets: the package's `hook/build.dart` bundles a `cdylib` into the host app and the generated bindings call into it with `@Native`. This is why the SDK requires Flutter >= 3.38 / Dart >= 3.10.

There is no dynamic library to load on the web, so `ffi.dart` splits native/web the same way the rest of the SDK does. **Only `ffi_io.dart` and files under `lib/src/data_stream/` whose names end in `_native.dart` (plus `ffi_bridged.dart`) may import `package:livekit_ffi/...`** — importing it from anywhere reachable on web pulls `dart:ffi` into a web compile and breaks `flutter build web`/`--wasm`. No generated `livekit_ffi` type may appear in a public API signature; convert at the boundary (`data_stream/ffi_bridged.dart`). Guard calls with `LiveKitFFI.isAvailable`.

### Data streams

`lib/src/data_stream/` has two implementations behind one interface (`data_streams.dart`, conditional import): `data_streams_native.dart` delegates to the Rust core, which implements **data streams v2** (inline single-packet sends, deflate-raw compression, UTF-8-aware chunking, MTU-bounded headers); `data_streams_web.dart` is the original Dart v1 code, kept because the cdylib can't run in a browser. `Room` on web does not use it: the web backend hands `Room` its own `DataStreams` (`backend/js/js_data_streams.dart`), so data streams there are livekit-client's.

Two things to know when touching the native path:

- **The core's push delegates cannot be used from Dart.** uniffi compiles a callback interface to `Pointer.fromFunction`, which is only valid on the isolate's thread, and the core invokes those delegates from its tokio runtime — the VM aborts with `Cannot invoke native callback outside an isolate`, which is not catchable. The managers are therefore built through the crate's `polled*` adapters (`livekit-ffi/src/core_modules/data_stream/polled.rs`), which implement the delegates *in Rust*, buffer into a channel, and expose an `async fn next_*` we await. `RemoteParticipantRegistryDelegate` is the one callback we implement directly, and it is safe: it is only called synchronously inside a `send*` future, which uniffi polls from the calling (Dart) thread.
- **Whoever awaits a `livekit_ffi` object is the only thing that may dispose it.** Freeing the Rust handle while a `next()`/`nextBatch()` is in flight is a use-after-free that surfaces as a SIGBUS with no Dart stack. Hence readers are disposed by their pump rather than from a subscription's `onCancel`, and `dispose()` calls `close()` on the queues to wake their pumps instead of releasing them directly.

### Local development loop

`livekit_ffi` is published on pub.dev and the normal dependency resolves it; its build hook downloads the matching prebuilt library from the `livekit-ffi` GitHub release, so no Rust toolchain is needed. To develop against unreleased crate changes, point both `pubspec.yaml` and `example/pubspec.yaml` at a sibling `rust-sdks` checkout with a `dependency_overrides` entry (`path: ../rust-sdks/livekit-ffi/packages/dart`, overrides do not propagate from a dependency, hence both) and produce or refresh the package with:

```sh
cd ../rust-sdks/livekit-ffi
cargo make dart-package    # generates packages/dart/: bindings, pubspec, build hook, host cdylib
cd -
flutter pub get
flutter test test/ffi/  # smoke test: calls buildVersion() across the FFI boundary
```

Requires `cargo-make`, `protoc` and `tera`. Re-run `cargo make dart-package` whenever the crate's exported surface changes — the build hook tracks the copied library, so a stale one won't be silently reused.

Two things to know about that hook: it picks the locally built library purely on target *OS*, not architecture, so a host build can be bundled into an iOS or Android build by mistake — verify the desktop target first when debugging. And its download mode (used when no local library is present) fetches `build-<triple>.zip` from the `livekit-ffi` GitHub release matching the package version and verifies its SHA-256, so a version whose release lacks assets fails at build time rather than at runtime.

## Web backend on livekit-client

On web, `Room` runs its session through `lib/src/core/backend/` instead of the Dart engine. livekit-client (the JS SDK) owns signaling, peer connections, reconnects, end-to-end encryption, RPC and data streams. Dart keeps capture, rendering, adaptive stream decisions and the participant model.

- `room_backend.dart` is the seam: `RoomBackend` (commands, `supportedFeatures`), `RoomBackendJoin`, and the `ParticipantIdentity` / `TrackSid` id types. `room_backend_event.dart` is the sealed `RoomBackendEvent` a backend reports through its sink. `Room` queues events in `BackendEventQueue` (held while a join is applied, dropped after a disconnect) and applies them in one exhaustive switch, so a new event does not compile until `Room` handles it.
- `js/` is the livekit-client backend: `bindings/` holds the typed extension types (one file per area, typed event subscriptions in `JsRoomEvents`, option objects as object literals), `convert.dart` the conversions, `js_event_bridge.dart` maps JS events to `RoomBackendEvent`, `js_room_backend.dart` the commands. The module is loaded at runtime from the web-only asset `assets/js/livekit-client.esm.js` (refresh with `scripts/fetch_livekit_js.sh <version>` and keep `kBundledLiveKitJsVersion` in sync).
- E2EE: `js_key_provider.dart` hands the keys of the app's `BaseKeyProvider` to a livekit-client key provider (on web `BaseKeyProvider` keeps them in Dart and starts no Dart worker). The worker is the web-only asset `assets/js/livekit-client.e2ee.worker.js`, written by the fetch script next to the module, `LIVEKIT_JS_E2EE_WORKER_URL` overrides where it is loaded from. RPC handlers and stream handlers are kept by the backend and installed on each livekit-client room.
- Only files under `lib/src/core/backend/js/` and `backend_web.dart` may import `dart:js_interop` for the backend, and only `bindings/module.dart` uses `dart:js_interop_unsafe`.
- A listener must not declare more arguments than livekit-client passes to its event, dart2js throws on that. Optional publish options are setters set only when Dart has a value, a key present with null replaces a livekit-client default.
- Code that talks to `room.engine` directly must check `room.backend` first, the engine is never connected when a backend is set. Features a backend lacks call `room.requireFeature(RoomBackendFeature...)`.
- Tests: `debugRoomBackendFactory` runs `Room` on `test/mock/fake_room_backend.dart` on the VM (`test/core/backend/`). `livekit_js_bundle_test.dart` checks the bindings against the bundled build (version, exports, event names and argument counts, members), run it after refreshing the bundle. The JS backend itself is only exercised in a browser.

## Common pitfalls (from issue history)

- `flutter_webrtc` is pinned to an exact version on purpose: livekit_client and flutter_webrtc must agree on the same WebRTC-SDK native pods, and mismatches break user builds (CocoaPods conflicts). Bump it only in sync with a matching WebRTC-SDK version.
- iOS `AVAudioSession` handling and reconnection-after-network-loss are the most frequent user-reported problem areas — change that code conservatively.
- Don't hand-edit version numbers: the verwalter release PR writes the version to every file listed in `verwalter.toml` (`pubspec.yaml`, `.version`, `README.md`, `lib/src/livekit.dart`, and the podspecs); `check_version.dart` fails CI on mismatch.

## Error-prone areas & anti-patterns (from bug/review history)

Most regressions live in `lib/src/core/` (`room.dart`, `engine.dart`, `signal_client.dart`) and `participant/local.dart` — connection lifecycle and async event plumbing. Recurring mistake classes:

- Un-awaited async state updates: callers observed half-initialized participants/publications because `updateFromInfo()`/`updateTrack()` weren't awaited. The `unawaited_futures`/`discarded_futures` lints exist for exactly this — write `unawaited(...)` only as a deliberate choice. Never emit events from constructors or factories; return data and let the caller sequence emissions.
- Iterating a collection across an `await`: event handlers mutate participants/publications/listener lists mid-iteration (`ConcurrentModificationError` — one fix swept 5 files). Snapshot with `.toList()` before iterating; for queues, copy-then-clear before processing.
- The reconnect/disconnect state machine runs on mutable flags (`_isClosed`, `_isReconnecting`, ...) and has historically produced duplicate or missing lifecycle events (double `DisconnectedEvent`, flags not reset on re-connect). When touching engine/room event flow: use `Room.emitWhenConnected(...)`, `createListener(synchronized: true)`, mind emit-vs-cleanup ordering, and add a regression test (see `test/core/room_e2e_test.dart`).
- Events or media tracks arriving before their dependent state exists: don't throw or drop — queue and flush (see `lib/src/core/pending_track_queue.dart`, TTL'd and flushed on connect/participant updates).
- Use-after-close on `StreamController`s crashed data streams: wrap controllers with `isClosed` guards (see `DataStreamController`), and when erroring a stream out, also close it.
- Don't rely on protobuf field defaults for state: republish-after-reconnect silently unmuted tracks because `muted` defaults to `false`. Pass prior state explicitly and reconcile local flags with server responses.
- Duplicate in-flight async operations: cache the future (`_future ??= ...`) and clear it on failure/disconnect (how `ensurePublisherConnected` is debounced), or use `lib/src/support/reusable_completer.dart`.
- Cleanup: extend `Disposable` and register teardown via `onDispose()` (run LIFO, each guarded so one failing disposer can't abort the rest); create event listeners through `createListener()` so they're cancelled with their owner.
- Native boundary: methods in `Native` swallow errors and `logger.warning` by default — if a failure must propagate (e.g. a mode change the caller depends on), document why. Platform-channel crossings are expensive in hot paths; batch data instead of calling per-frame/per-sample.

## Code style

- Lints: `package:lints/recommended` plus repo rules in `analysis_options.yaml` — single quotes, `prefer_final_locals`, `unawaited_futures`, `discarded_futures`, `avoid_print`.
- `dart format` with `page_width: 120`; imports sorted with `import_sorter`.
- Every source file carries the Apache-2.0 license header.

## Releases

Releases use [verwalter](https://github.com/livekit/verwalter), configured in `verwalter.toml`. Every PR that affects the published package needs a changeset in `.changeset/`, written with `verwalter changeset --level patch|minor|major --package livekit_client --summary "..."` or by hand:

```md
---
livekit_client: patch
---

Fix audio frame generation when publishing
```

The summary is one sentence for users of the package, without the PR number (the changelog adds it and the author). CI (`changeset-check.yaml`) fails a PR without one, and runs `dart-apitool` against the PR's base commit to require a `major` changeset for breaking public-API changes. PRs that only touch CI workflows or repo tooling take the `internal` label instead, a changeset would put noise in the user facing changelog.

Each push to `main` regenerates one release PR (`release/main`) from the pending changesets. Never edit it by hand: a fix goes to `main` with its own changeset. Merging it tags `vX.Y.Z`, creates the GitHub release and publishes to pub.dev (`release.yaml`, which starts `publish.yaml` on the tag). `verwalter status` names the next step when a release step failed; re-run that step, never retag.
