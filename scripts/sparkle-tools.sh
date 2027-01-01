#!/usr/bin/env bash
# Sparkle's release tools for macOS arm64: download, verify SHA-256, cache in .tools/, print the path of
# bin/generate_appcast (sign_update sits beside it). SwiftLint and XcodeGen come from basalt-swift-standard.
# Usage: scripts/sparkle-tools.sh
#        scripts/sparkle-tools.sh --self-test   (proves a checksum mismatch is rejected)
# Bump: change the version and checksum below, and the version in apple/project.yml.
set -euo pipefail

# Sparkle's release tools (generate_appcast; sign_update sits beside it). The version apple/project.yml pins.
# Digest: `gh api repos/sparkle-project/Sparkle/releases/tags/<version>` (assets[].digest).
SPARKLE_VERSION="2.11.2"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
SPARKLE_SHA256="5bf1bedbee125ed4de7fa2499969976ba5bd8e2a5bd0c2e3a6ad8757178ac528"
SPARKLE_BIN="bin/generate_appcast"

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# fetch <url> <sha256> <dest-dir> <relative-binary>: leaves <dest-dir> populated or fails.
fetch() {
  local url="$1" sha="$2" dest="$3" rel="$4"
  # A subshell scopes the cleanup trap to this call; a RETURN trap would leak into later functions.
  (
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    curl --fail --silent --show-error --location --retry 3 --max-time 300 "$url" \
      --output "$work/archive"
    actual=$(shasum -a 256 "$work/archive" | cut -d' ' -f1)
    if [[ "$actual" != "$sha" ]]; then
      echo "checksum mismatch: expected $sha, got $actual" >&2
      exit 1
    fi
    mkdir -p "$work/out"
    case "$url" in
      *.tar.xz) tar -xJf "$work/archive" -C "$work/out" ;;
      *) unzip -q "$work/archive" -d "$work/out" ;;
    esac
    chmod +x "$work/out/$rel"
    rm -rf "$dest"
    mkdir -p "$(dirname "$dest")"
    mv "$work/out" "$dest"
  )
}

self_test() {
  local good
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  mkdir "$work/src"
  printf '#!/bin/sh\n' >"$work/src/tool"
  (cd "$work/src" && zip -q "$work/tool.zip" tool)
  good=$(shasum -a 256 "$work/tool.zip" | cut -d' ' -f1)
  if fetch "file://$work/tool.zip" "$(printf '0%.0s' {1..64})" "$work/bad" tool 2>/dev/null; then
    echo "self-test failed: a wrong checksum was accepted" >&2
    exit 1
  fi
  [[ ! -e "$work/bad" ]] || { echo "self-test failed: rejected archive was installed" >&2; exit 1; }
  fetch "file://$work/tool.zip" "$good" "$work/good" tool
  [[ -x "$work/good/tool" ]] || { echo "self-test failed: valid archive not installed" >&2; exit 1; }
  echo "sparkle-tools.sh self-test ok"
}

if [[ "${1:-}" == "--self-test" ]]; then
  (self_test)
  exit 0
fi

if [[ "$(uname -s)-$(uname -m)" != "Darwin-arm64" ]]; then
  echo "sparkle-tools.sh supports macOS arm64 only" >&2
  exit 1
fi

dest="$root/.tools/sparkle-$SPARKLE_VERSION"
bin="$dest/$SPARKLE_BIN"

if [[ ! -x "$bin" ]]; then
  echo "fetching sparkle $SPARKLE_VERSION" >&2
  fetch "$SPARKLE_URL" "$SPARKLE_SHA256" "$dest" "$SPARKLE_BIN" >&2
fi
echo "$bin"
