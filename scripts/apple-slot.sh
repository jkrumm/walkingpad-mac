#!/usr/bin/env bash
# apple-slot.sh <cmd…> — run an Xcode build inside the mini's machine budget (same guard as iris's scripts/apple-slot; copied from ntfy-mac).
#
#   on the mini  one of the factory's host-wide test slots, in the factory's apple class (the step name ends in -apple):
#                that class is the only guard across repos. No lock file: a job waiting for a slot holds nothing.
#   elsewhere    (hosted CI, the MacBook; no `factory`): the bare command
#
# Exit 75 = no slot within the factory's wait (factory slot run).
set -u

[[ $# -gt 0 ]] || {
  echo "usage: apple-slot.sh <cmd…>" >&2
  exit 2
}

command -v factory >/dev/null 2>&1 || exec "$@"

exec factory slot run --name walkingpad-mac-apple -- "$@"
