#!/usr/bin/env bash
#
# Keep ~/.local/state/nas/artifacts a link to the NAS mount while the NAS
# answers, and to nowhere while it does not.
#
# kache reads and writes its shared cache through this link rather than through
# the mount. On a mount whose server is gone (the laptop away from home, the
# network down) every access waits for its timeout, and kache makes one per
# crate: a 9 second build took 3 minutes. A path that is not there costs
# nothing, and kache takes the cache up again by itself when it is back.
#
# "Nowhere" is a link to a path that cannot be created, not a missing link:
# kache would make a directory in its place and fill that.
#
# nas-link.sh          check every few seconds, for ever (nas-link.service)
# nas-link.sh --once   check once, and say which it is
set -uo pipefail

MOUNT=/mnt/matterhorn/artifacts
SERVER=192.168.3.3 PORT=2049
LINK="$HOME/.local/state/nas/artifacts"
AWAY=/nonexistent/nas-is-away
EVERY=5

# The port first: it says no within 2 seconds, without touching the mount.
answers() {
  timeout 2 bash -c "</dev/tcp/$SERVER/$PORT" 2>/dev/null &&
    timeout -k 1 6 ls "$MOUNT/kache" >/dev/null 2>&1
}

point_at() {
  [[ "$(readlink "$LINK" 2>/dev/null)" != "$1" ]] || return 0
  mkdir -p "${LINK%/*}"
  # Something made a real directory here: out of the way, but kept.
  if [[ -e "$LINK" && ! -L "$LINK" ]]; then
    mv "$LINK" "$LINK.bak.$(date +%Y%m%d_%H%M%S)" || return 1
  fi
  # Renamed into place, so that there is never a moment without a link.
  ln -sfn "$1" "$LINK.new" && mv -T "$LINK.new" "$LINK" && echo "now $1"
}

check() { if answers; then point_at "$MOUNT"; else point_at "$AWAY"; fi; }

if [[ "${1:-}" == --once ]]; then
  check >/dev/null
  readlink "$LINK"
  exit
fi
while :; do
  check
  sleep "$EVERY"
done
