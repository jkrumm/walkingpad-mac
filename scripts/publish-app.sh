#!/usr/bin/env bash
# Puts the signed and notarized WalkingPad.app into the update feed the host serves under /app/, where the installed
# app takes it by itself. Usage: scripts/publish-app.sh <WalkingPad.app>
#
# The zip is signed with the app's own Sparkle EdDSA key (SPARKLE_KEY_FILE, default
# ~/.local/state/apple-developer/sparkle-walkingpad-ed25519.key; --ed-key-file, the keychain path hangs headless).
# The download URL is the host URL (WALKINGPAD_HOST_URL, else ~/.local/state/walkingpad/door-url), in no tracked file.
set -euo pipefail

fail() {
  echo "publish-app: $*" >&2
  exit 1
}

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app="${1:?usage: publish-app.sh <WalkingPad.app>}"
[[ -d "$app" ]] || fail "no app bundle at $app (run make app-release)"
key="${SPARKLE_KEY_FILE:-$HOME/.local/state/apple-developer/sparkle-walkingpad-ed25519.key}"
[[ -r "$key" ]] || fail "no Sparkle key at $key"
feed="${APP_FEED_DIR:-$HOME/.local/state/walkingpad/client/feed}"
host_url="${WALKINGPAD_HOST_URL:-}"
[[ -n "$host_url" ]] || host_url="$(head -n 1 "${HOME}/.local/state/walkingpad/door-url" 2>/dev/null || true)"
[[ -n "$host_url" ]] || fail "no host URL: set WALKINGPAD_HOST_URL or write ~/.local/state/walkingpad/door-url"

build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
[[ "$build" =~ ^[0-9]+$ ]] || fail "CFBundleVersion is not a number"
name="WalkingPad-$build.zip"
bin="$(dirname "$("$root/scripts/tools.sh" sparkle)")"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ditto -c -k --sequesterRsrc --keepParent "$app" "$work/$name"
"$bin/generate_appcast" --ed-key-file "$key" --maximum-deltas 0 \
  --download-url-prefix "${host_url%/}/app/" "$work" >/dev/null

appcast="$work/appcast.xml"
[[ -f "$appcast" ]] || fail "generate_appcast wrote no appcast.xml"
signature="$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' "$appcast" | head -n 1)"
[[ -n "$signature" ]] || fail "the appcast item is not signed (is the key the pair of SUPublicEDKey?)"
grep -q "<sparkle:version>$build</sparkle:version>" "$appcast" || fail "sparkle:version is not $build"
"$bin/sign_update" --verify --ed-key-file "$key" "$work/$name" "$signature" >/dev/null \
  || fail "sign_update --verify rejects the archive"

# The archive first, the appcast last: the feed never names a file that is not there.
mkdir -p "$feed"
cp "$work/$name" "$feed/.$name" && mv "$feed/.$name" "$feed/$name"
cp "$appcast" "$feed/.appcast.xml" && mv "$feed/.appcast.xml" "$feed/appcast.xml"
# The one before stays for a download already under way.
find "$feed" -name 'WalkingPad-*.zip' | sort -t- -k2 -n -r | tail -n +3 | while IFS= read -r old; do rm -f "$old"; done
git -C "$root" rev-parse HEAD:apple >"$feed/source"
echo "published: build $build ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")) into $feed"
