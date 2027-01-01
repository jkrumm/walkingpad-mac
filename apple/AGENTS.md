# AGENTS.md — apple/ (Swift menu bar client)

Loaded when a file under `apple/` is read. Paths are from the repo root. Parent: `AGENTS.md`.

- The app is a client of the host's HTTP API and owns no Bluetooth and no database. A response
  shape changes in Go first: edit `internal/api/types.go`, run `make contracts`, commit the
  fixtures, then make PadKit's models decode them. Never hand-write a shape a fixture defines; a
  new fixture also needs its model in `ContractTests.shapes`, or `swift test` fails.
- basalt-swift is pinned by revision in `apple/project.yml`. Colors and radii are its `Theme` (product `BasaltCore`);
  login item, windows and Keychain are `BasaltApp`; the offscreen renderer is `BasaltUITesting`, linked by the snapshot and
  test targets only. PadKit stays free of it; a gap is filed on basalt-swift, never copied here. Its rules are
  `rules/apple-ui.md` in that repo. The accent is the asset catalog's `AccentColor`, which yields to the color
  picked in macOS: never `Theme.Accent`, and no `.tint` on a scene or view (Stop's red is the one).
- Never send `POST /start`, `/stop`, `/speed` or `/pref/*` to the live host from a test or a
  proof: the belt is a physical machine with a person on it. GETs against `http://127.0.0.1:7706`
  are fine (`make test-live`).
- Every `xcodebuild` goes through `$(APPLE_SLOT)` in the Makefile (`basalt-apple-slot`). Edit `apple/project.yml`, never the
  generated project. Swift 6 language mode with complete concurrency checking; warnings are errors in
  the app and in PadKit. swift-format owns layout (`.swift-format`), SwiftLint `--strict` owns the
  rest. The rules are the shared standard of `basalt-config`: `.swiftlint.base.yml` and `.swift-format` are written by
  `basalt-swift-standard write` (never edit them), `.swiftlint.yml` holds this repo's paths and exceptions, and
  `make lint-swift` runs its `check` and takes the pinned SwiftLint and XcodeGen from its `tool` verb.
- The app's bundle id is `com.jkrumm.walkingpad.client`; `com.jkrumm.walkingpad` is the host daemon,
  whose Bluetooth grant is tied to that id.
- History (`HistoryStore` in PadKit, `HistoryView`) only issues GETs. A day is the host's local calendar day and a
  walk counts on the day it started (`GET /summary/days`, `docs/protocol.md` section 8).
- Every control has a VoiceOver name and an identifier starting `belt.`, `history.` or `settings.`, so an agent can drive
  it. `apple/WalkingPadViewTests` (`make test-views`, part of `check-apple`) checks that in every snapshot scenario, and
  History's keyboard and place. It has no host app: it compiles the app's sources without `WalkingPadApp.swift` and
  `Snapshots/SnapshotEntry.swift`, so a type a view needs stays out of those two.
- History keeps its place until the app quits: `HistoryStore` holds the open walk and the list's offset, the list stays
  alive under the detail, and a reload asks for as many walks as are loaded. Only the chart range outlives a restart.
- `PadStore` (PadKit) is the one source of truth: it polls `GET /status` (`PollingPolicy`: 1 s while the
  belt moves or its state is unknown, a session is open or the popover shows, 10 s otherwise, never without a host or while
  the display is dark: one request when it lights up, and an opening popover clears the flag), maps every
  answer to one `PadPhase` and sends the commands. `status` and `phase` are written only when they differ apart from
  `observedAt`, so a time that moves with every answer goes in an unobserved property. A start or speed change whose last
  answer is older than 15 s reads `/status` first and sends nothing when that fails; Stop never waits for a read. Views and hotkeys only read it and call it; behaviour
  goes into PadKit with a test; the app target's views have `WalkingPadViewTests` (below). Speed changes only while `active`, and a queued
  speed goes out only after a fresh `/status` still reads active: the host answers `/speed` on a stopped
  belt with 409. `canStop` is true whenever the belt may
  move (starting or active, any command in flight, an unconfirmed stop, or moving when the pad or host dropped
  out). A stop cancels the pending request without waiting for it, and only the newest command's return counts.
  An unknown belt state is its own phase: no Start, and Stop as long as the last known state moved. `toggle()` stops without a read, and
  starts only after a fresh `/status` reads standing.
- Shortcuts, Spotlight and Siri: `WalkingPad/Intents.swift` only calls PadKit `WalkActions`, which holds the rules
  (Start and speed act on a fresh `/status`, Stop sends without one). `AppDelegate.init` hands it to
  `AppDependencyManager` after the saved host is configured. `make check-apple` fails without `Metadata.appintents`.
- Settings is a `Window` scene, never the `Settings` scene (an accessory app cannot bring it forward). Settings and History
  open through `WindowCoordinator` (`\.windows` in the environment, never `openWindow` from a view): the app has a Dock
  icon and a Cmd-Tab entry while one is open and is a menu bar app again after the last closes. The popover does not count.
  The host URL and start speed live in UserDefaults (`-hostURL <url>` overrides the URL for one run),
  the token in the Keychain (`KeychainTokenStore`: its service and account never change, a test pins them). PadKit `HostAccess` owns the token rule: an unreadable one is read again on the first
  401, when the popover or Settings opens and on Connect, never by polling, and is never deleted. Hotkeys are KeyboardShortcuts, pinned exactly in `apple/project.yml`.
- Launch at login is `BasaltApp`'s `LoginItemRow`, its states and texts included; tests and snapshots hand it
  `InMemoryLoginItem`.
- KeyboardShortcuts writes a Name's `initial:` shortcut into UserDefaults on first read, so changing a default reaches no
  existing install: a default change needs its own one-time migration (PadKit, with a test) that resets only a stored
  shortcut still equal to the previous default. KeyboardShortcuts drops a
  failed Carbon registration silently; Settings reads `KeyboardShortcuts.isEnabled(for:)` to warn (the snapshot build runs no
  listener and skips it). The menu bar title's values are `MenuBarValues` (PadKit, UserDefaults `menuBarValues`).
- The app icon is `apple/branding/AppIcon.icns` split into `apple/WalkingPad/Assets.xcassets/AppIcon.appiconset`
  (`iconutil -c iconset`); never redraw the mark.
- **Release and update:** `make app-release` signs (Developer ID), notarizes and staples the app with the shared
  `basalt-mac-release` (`apple/release.json`; a missing feature is filed on basalt-config); `make app-publish` (run by
  `make deploy` when `apple/` changed, markdown aside) puts it into the feed the installed app updates itself from. `make install-macbook` is
  the first setup of a MacBook only, never per build. `Updater.swift` restarts the app only when `PadStore.canRelaunch()`.
  Sparkle is pinned twice, `apple/project.yml` and `scripts/sparkle-tools.sh`; its `Autoupdate` is signed like every nested binary. `app-release` holds the Apple slot and notarization can queue for hours: read `docs/app-install.md` before
  running either, and run `app-release` in the background with its exit code in a log.
- A change to a file `scripts/docs-images.sh` hashes fails `make check-fast` until `make docs-images` redraws the README
  pictures in `docs/images/`; look at them before you commit.
- `make snapshots` builds the `WalkingPadSnapshots` target (the app's sources with `SNAPSHOT_HARNESS`, its own bundle id,
  own derived data `apple/.dd-snap`) and draws
  the popover in every `PadPhase`, Settings and the History window (`history-*`), light and dark, offscreen
  against an in-memory host into `apple/.snapshots/` (`SNAP_DIR` overrides). `SNAP_LIVE_URL=http://127.0.0.1:7706`
  adds `popover-live-*` and `history-live-*` from the running host (GET only) and prints its state;
  `SNAP_LIVE_NOW=YYYY-MM-DD` sets History's "today" when the host's walks are old. Temp HOME, no Keychain,
  no login item, no network otherwise. Look at the PNGs after a UI change; there is no golden file.
  An offscreen window of an accessory app is never active, so a control can draw greyed.
