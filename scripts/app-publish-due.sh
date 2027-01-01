#!/usr/bin/env bash
# Exit 0 when `make deploy` should publish the menu bar app: apple/, markdown aside, differs from the tree the update
# feed records. A machine without the update key never publishes.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
key="${SPARKLE_KEY_FILE:-$HOME/.local/state/apple-developer/sparkle-walkingpad-ed25519.key}"
feed="${APP_FEED_DIR:-$HOME/.local/state/walkingpad/client/feed}"

if [[ ! -r "$key" ]]; then
  echo "app update    : skipped, no update key on this machine"
  exit 1
fi
if [[ ! -e "$feed/source" ]]; then
  echo "app update    : the feed records no app, publishing"
  exit 0
fi
rc=0
git -C "$root" diff --quiet "$(cat "$feed/source")" HEAD:apple -- . ':(exclude)*.md' || rc=$?
case "$rc" in
  0)
    echo "app update    : the feed already holds this app"
    exit 1
    ;;
  1) echo "app update    : apple/ changed, publishing" ;;
  *) echo "app update    : could not compare with the feed's recorded tree (git exit $rc), publishing" ;;
esac
