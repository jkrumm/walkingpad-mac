# Release, self-update and first install of the menu bar app

The menu bar app is released with `make app-release`, reaches installed MacBooks through the update feed, and is set up once per MacBook with `make install-macbook`.

`make app-release` builds Release (`apple/.dd-release`, arm64, `MARKETING_VERSION` is the
`scripts/build-version.sh` sha, `CURRENT_PROJECT_VERSION` the commit count), copies it to
`~/.local/state/walkingpad/client/WalkingPad.app` and calls `basalt-mac-release` (the shared release tool, from the pinned
`basalt-config`) `sign` and `notarize` with `apple/release.json`: Developer ID, Hardened Runtime, secure timestamp, no
entitlements on the app, notarization and stapling. The config reaches the app through the link `apple/.dd-release/client`.
`make verify-app` runs `basalt-mac-release verify --release` and checks the bundle id. `NOTARIZE=0` signs only
(`verify-app` then takes `NOTARIZE=0` too). Credentials come from the environment or
`secrets-run read op://mini/apple-developer/<field>` (`APPLE_CREDENTIALS_ITEM`); the team id is in no file and no log.
The xcodebuild, the signing and the notarization run in the Apple slot (`basalt-apple-slot`), so a notarization holds the
Apple slot for up to `NOTARY_TIMEOUT` (40m; a first submission can queue for hours): run it in the background with its exit
code in a log. The submission id is printed before the wait; after a timeout `make app-release-resume ID=<id>` waits on the
same submission and staples, without a build or a new signature.
## Updates

A built app reaches an installed MacBook by itself. `make deploy` runs `make app-publish` when `apple/`, markdown files aside, differs from what
the feed holds (`scripts/app-publish-due.sh`): `app-release`, `verify-app`, then `scripts/publish-app.sh` writes the zip and a
signed `appcast.xml` into `~/.local/state/walkingpad/client/feed`. The host serves those two under `GET /app/` behind the
remote token (`docs/protocol.md` section 8), so nothing is published outside the tailnet.

The app (Sparkle, `apple/WalkingPad/Updater.swift`) asks at launch (or within a minute of a first host and token) and hourly with the URL and token it already has,
downloads without a window and restarts into the new build once a fresh `/status` shows the belt cannot be moving and the display is lit
(`PadStore.canRelaunch()`).
Sparkle's own helper, signed by the same team, replaces the app, so macOS App Management allows it; a copy over ssh is
refused with "Operation not permitted". An update keeps the host URL (UserDefaults) and the Keychain token.

The update key is the file `~/.local/state/apple-developer/sparkle-walkingpad-ed25519.key` (mode 0600, outside every repo),
its public half `SUPublicEDKey` in `apple/project.yml`. Without the file nothing is published. Losing it means a new pair
and one more `make install-macbook`.

## First setup of a MacBook

`make install-macbook` pulls the released bundle to `~/Applications/WalkingPad.app` on the MacBook through one ask-human dialog:
rsync from the mini, signature, staple, Gatekeeper and version checks, host URL into UserDefaults and the remote token
(`walkingpad token`) into the login Keychain with the app trusted (each only when unset), relaunch. It is needed once
per MacBook, never per build. The token travels ssh stdout to a shell variable
to `security -i` stdin: never in the dialog, argv, output or a file. The door URL is in no tracked file: it is read from
`WALKINGPAD_HOST_URL` or `~/.local/state/walkingpad/door-url`. The keychain unlock and the Developer ID lookup of the app release (`Makefile`, `basalt-mac-release`) are deliberately separate from `scripts/build-app-bundle.sh` (the daemon bundle falls back to ad-hoc, a release must fail closed). Test: `scripts/test-install-macbook.sh`. Never send a belt
command to prove an install; the owner does the first live start.
