#!/usr/bin/env bash
# Tests scripts/app-publish-due.sh against a temporary key and feed.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export SPARKLE_KEY_FILE="$tmp/key" APP_FEED_DIR="$tmp/feed"

fail() {
  echo "FAIL $1" >&2
  exit 1
}
due() { "$root/scripts/app-publish-due.sh" >/dev/null; }

due && fail "without a key nothing is published"
echo key >"$SPARKLE_KEY_FILE"
due || fail "an empty feed is due"
mkdir -p "$APP_FEED_DIR"
git -C "$root" rev-parse HEAD:apple >"$APP_FEED_DIR/source"
due && fail "the same app is not published again"
echo other >"$APP_FEED_DIR/source"
due || fail "a changed app is due"
echo "app-publish-due: ok"
