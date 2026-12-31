#!/usr/bin/env bash
# Exit 0 when `make deploy` should publish the menu bar app: apple/ differs from what the update feed holds. A machine
# without the update key never publishes.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
key="${SPARKLE_KEY_FILE:-$HOME/.local/state/apple-developer/sparkle-walkingpad-ed25519.key}"
feed="${APP_FEED_DIR:-$HOME/.local/state/walkingpad/client/feed}"

if [[ ! -r "$key" ]]; then
  echo "app update    : skipped, no update key on this machine"
  exit 1
fi
if [[ "$(git -C "$root" rev-parse HEAD:apple)" == "$(cat "$feed/source" 2>/dev/null || true)" ]]; then
  echo "app update    : the feed already holds this app"
  exit 1
fi
echo "app update    : apple/ changed, publishing"
