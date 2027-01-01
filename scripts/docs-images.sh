#!/usr/bin/env bash
# The README pictures in docs/images/ and the guard that they are current.
#   docs-images.sh          draw them with `make snapshots` and record the hash of what decides them
#   docs-images.sh --check  compare that hash, without a build
# The hash covers sources, not pixels: drawing differs between macOS versions.
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."

images=docs/images
record=$images/.sources
pictures=(popover-active-light popover-long-light history-30-light settings-light)

sources() {
  {
    find apple/WalkingPad -name '*.swift' -not -path '*/Snapshots/*'
    printf '%s\n' \
      apple/Packages/PadKit/Sources/PadKit/{PadFormat,SpeedRange,MenuBarValues}.swift \
      apple/WalkingPad/Snapshots/Snapshot{History,Host,Runner}.swift
  } | sort
}

sources_hash() {
  local files revision sums
  files=$(sources)
  revision=$(sed -n '/^  basalt-swift:/,/revision:/s/^ *revision: *//p' apple/project.yml)
  [ -n "$revision" ] || { echo "docs-images: no basalt-swift revision in apple/project.yml" >&2; return 1; }
  # A missing file makes shasum fail, and set -e ends the run.
  # shellcheck disable=SC2086 # one path per line, none with a space
  sums=$(shasum -a 256 $files)
  printf '%s\n%s\n' "$sums" "$revision" | shasum -a 256 | cut -d' ' -f1
}

case "${1:-}" in
  --check)
    current=$(sources_hash)
    if [ "$current" != "$(cat "$record" 2>/dev/null)" ]; then
      echo "docs-images: the README pictures are older than the app: run make docs-images and look at the pictures" >&2
      exit 1
    fi
    ;;
  "")
    out=$(mktemp -d)
    trap 'rm -rf "$out"' EXIT
    # Public repo: never draw a running host into these pictures.
    unset SNAP_LIVE_URL SNAP_LIVE_TOKEN SNAP_LIVE_NOW
    make snapshots SNAP_DIR="$out"
    for name in "${pictures[@]}"; do
      cp "$out/$name.png" "$images/$name.png"
    done
    sources_hash >"$record"
    echo "docs-images: wrote $images, look at the pictures"
    ;;
  *)
    echo "usage: docs-images.sh [--check]" >&2
    exit 2
    ;;
esac
