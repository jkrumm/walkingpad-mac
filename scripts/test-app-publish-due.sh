#!/usr/bin/env bash
# Tests scripts/app-publish-due.sh in a temporary repo, against a temporary key and feed.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export SPARKLE_KEY_FILE="$tmp/key" APP_FEED_DIR="$tmp/feed"

# A git hook exports the outer repo's GIT_DIR, which would send the commits below into it.
unset $(git rev-parse --local-env-vars)
repo="$tmp/repo"
git init -q "$repo"
mkdir -p "$repo/scripts" "$repo/apple"
cp "$root/scripts/app-publish-due.sh" "$repo/scripts/"

commit() { # <file under apple/> <content>
  echo "$2" >"$repo/apple/$1"
  git -C "$repo" add apple
  git -C "$repo" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null \
    commit -qm "$1"
}
# publish-app.sh records the same value.
record() { git -C "$repo" rev-parse HEAD:apple >"$APP_FEED_DIR/source"; }
fail() {
  echo "FAIL $1" >&2
  exit 1
}
due() { "$repo/scripts/app-publish-due.sh" >/dev/null; }

commit App.swift one
due && fail "without a key nothing is published"
echo key >"$SPARKLE_KEY_FILE"
due || fail "an empty feed is due"
mkdir -p "$APP_FEED_DIR"
record
due && fail "the same app is not published again"
commit AGENTS.md prose
due && fail "a markdown edit is not published"
commit App.swift two
due || fail "a changed Swift file is due"
echo other >"$APP_FEED_DIR/source"
out="$("$repo/scripts/app-publish-due.sh" 2>/dev/null)" || fail "an unknown recorded tree is due"
[[ "$out" == *"could not compare"* ]] || fail "an unknown recorded tree is named"
echo "app-publish-due: ok"
