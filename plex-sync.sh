#!/bin/sh
# Nightly TheIntroDB -> Plex marker sync, writing while Plex is running.
# Run in the normal router shell.
#
#   sh plex-sync.sh            # update plex-sync if needed, then run a sync now
#   sh plex-sync.sh install    # install plex-sync + schedule it every night
#   sh plex-sync.sh update     # only install/update plex-sync, no sync
#   sh plex-sync.sh uninstall  # remove the schedule
#
# plex-sync itself is downloaded from GitHub (TheIntroDB/plex-sync releases) into
# /opt/plex-sync, checked against the release's checksums.txt, and checked for a
# newer release before every run. Set PLEX_SYNC_AUTO_UPDATE=0 to stop updating
# (it is still installed if missing). The previous binary is kept as plex-sync.old.
#
# Needs: Plex running, wget with https (opkg install wget-ssl ca-certificates),
# and "JFFS custom scripts and configs" enabled for the schedule to survive reboots.

PATH=/opt/bin:/opt/sbin:/sbin:/bin:/usr/sbin:/usr/bin
set -u

BASE="${PLEX_SYNC_DIR:-/opt/plex-sync}"
BIN="$BASE/plex-sync"
LOG="$BASE/nightly.log"
LOCK="$BASE/nightly.lock"
SCRIPT="$BASE/plex-sync.sh"

REPO=TheIntroDB/plex-sync
# where releases come from (override only for a mirror or for testing)
API_BASE="${PLEX_SYNC_API_BASE:-https://api.github.com}"
DL_BASE="${PLEX_SYNC_DL_BASE:-https://github.com}"
AUTO_UPDATE="${PLEX_SYNC_AUTO_UPDATE:-1}"
case "$(uname -m)" in
aarch64 | arm64) ARCH=arm64 ;;
armv7l | armv6l) ARCH=arm ;;
x86_64) ARCH=amd64 ;;
*) ARCH="" ;;
esac

# 05:30 daily, after Plex's default 02:00-05:00 maintenance window.
# Format: minute hour day month weekday
CRON_TIME="30 5 * * *"
# Kill the run if it is still going after this many seconds (4 hours).
MAX_SECONDS=14400

# --- settings plex-sync reads from the environment ---
export PLEX_CONFIG_DIR="${PLEX_CONFIG_DIR:-/opt/var/plex/Plex Media Server}"
export PLEX_SYNC_STATE_DIR="${PLEX_SYNC_STATE_DIR:-$BASE/state}"
export PLEX_SYNC_ALLOW_LIVE=true
# export TIDB_API_KEY="your-key"           # optional, raises the daily allowance
# export PLEX_SYNC_CHAPTERS=true           # optional, use chapter names as a fallback

# "is this program on the PATH?" without relying on `command -v`, which
# misbehaves in some router shells
have() {
  _oldifs=$IFS
  IFS=:
  for _d in $PATH; do
    if [ -x "$_d/$1" ]; then
      IFS=$_oldifs
      return 0
    fi
  done
  IFS=$_oldifs
  return 1
}

log() {
  echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG"
  # when run by hand, show it on screen too
  [ -t 1 ] && echo "$*"
  return 0
}

# is dotted version $1 strictly newer than $2 ? (numeric, part by part)
ver_gt() {
  _a=$1
  _b=$2
  while [ -n "$_a" ] || [ -n "$_b" ]; do
    _x=${_a%%.*}
    _y=${_b%%.*}
    if [ "$_x" = "$_a" ]; then _a=""; else _a=${_a#*.}; fi
    if [ "$_y" = "$_b" ]; then _b=""; else _b=${_b#*.}; fi
    _x=${_x:-0}
    _y=${_y:-0}
    [ "$_x" -gt "$_y" ] 2>/dev/null && return 0
    [ "$_x" -lt "$_y" ] 2>/dev/null && return 1
  done
  return 1
}

# version of the installed plex-sync, from `plex-sync version` ("plex-sync 0.7.1 (...)")
local_version() {
  [ -x "$BIN" ] || return 0
  "$BIN" version 2>/dev/null | sed -n 's/^plex-sync v\{0,1\}\([0-9][0-9.]*\).*/\1/p' | head -1
}

# newest published release tag, e.g. v0.7.1 (drafts and pre-releases are not included)
latest_tag() {
  wget -q -T 20 -O - "$API_BASE/repos/$REPO/releases/latest" 2>/dev/null |
    sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1
}

# Install plex-sync, or replace it with a newer release. Returns 0 when the
# installed copy is fine (updated or already current), 1 when it could not be
# checked or updated. A failed update never touches the working binary.
update_binary() {
  [ -n "$ARCH" ] || {
    log "UPDATE: unsupported CPU ($(uname -m)), cannot download plex-sync"
    return 1
  }
  have wget || {
    log "UPDATE: wget not found"
    return 1
  }

  _tag=$(latest_tag)
  if [ -z "$_tag" ]; then
    log "UPDATE: could not read the latest release from GitHub (offline or rate limited), keeping the current version"
    return 1
  fi
  _new=${_tag#v}
  case "$_new" in
  '' | *[!0-9.]*)
    log "UPDATE: unexpected release tag '$_tag', skipping"
    return 1
    ;;
  esac

  _cur=$(local_version)
  if [ -n "$_cur" ] && ! ver_gt "$_new" "$_cur"; then
    log "UPDATE: plex-sync $_cur is current (latest release: $_new)"
    return 0
  fi
  log "UPDATE: ${_cur:-not installed} -> $_new"

  _tmp="$BASE/update.tmp"
  _asset="plex-sync_${_new}_linux_${ARCH}.tar.gz"
  _url="$DL_BASE/$REPO/releases/download/$_tag"
  rm -rf "$_tmp"
  mkdir -p "$_tmp" || return 1

  if ! wget -q -T 120 -O "$_tmp/$_asset" "$_url/$_asset"; then
    log "UPDATE: download of $_asset failed"
    rm -rf "$_tmp"
    return 1
  fi
  if ! wget -q -T 30 -O "$_tmp/checksums.txt" "$_url/checksums.txt"; then
    log "UPDATE: could not download checksums.txt, not installing an unverified file"
    rm -rf "$_tmp"
    return 1
  fi
  if ! have sha256sum; then
    log "UPDATE: sha256sum not found (opkg install coreutils-sha256sum), not installing an unverified file"
    rm -rf "$_tmp"
    return 1
  fi
  _want=$(awk -v a="$_asset" '$2 == a || $2 == "*" a { print $1 }' "$_tmp/checksums.txt" | head -1)
  _got=$(sha256sum "$_tmp/$_asset" | awk '{ print $1 }')
  if [ -z "$_want" ] || [ "$_want" != "$_got" ]; then
    log "UPDATE: checksum mismatch for $_asset (wanted '${_want:-none}', got '$_got'), keeping the current version"
    rm -rf "$_tmp"
    return 1
  fi

  if ! tar -xzf "$_tmp/$_asset" -C "$_tmp" plex-sync 2>/dev/null || [ ! -f "$_tmp/plex-sync" ]; then
    log "UPDATE: could not unpack plex-sync from $_asset"
    rm -rf "$_tmp"
    return 1
  fi
  chmod 755 "$_tmp/plex-sync"
  _check=$("$_tmp/plex-sync" version 2>/dev/null | sed -n 's/^plex-sync v\{0,1\}\([0-9][0-9.]*\).*/\1/p' | head -1)
  if [ "$_check" != "$_new" ]; then
    log "UPDATE: the downloaded binary did not run or reports version '${_check:-none}' instead of $_new, keeping the current version"
    rm -rf "$_tmp"
    return 1
  fi

  [ -f "$BIN" ] && cp -f "$BIN" "$BIN.old"
  if ! mv -f "$_tmp/plex-sync" "$BIN"; then
    log "UPDATE: could not move the new binary into place"
    rm -rf "$_tmp"
    return 1
  fi
  rm -rf "$_tmp"
  log "UPDATE: installed plex-sync $_new (previous copy kept as $BIN.old)"
  return 0
}

install_schedule() {
  mkdir -p "$BASE"
  update_binary || [ -x "$BIN" ] || echo "WARNING: plex-sync is not installed yet (see $LOG). The schedule will retry every night."
  # keep a copy at a fixed path so cron and services-start can find it
  if [ "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")" != "$SCRIPT" ]; then
    cp "$0" "$SCRIPT" || exit 1
  fi
  chmod 755 "$SCRIPT"
  rm -f "$BASE/nightly.sh"   # old name from an earlier version of this script

  LINE="cru a plexsync \"$CRON_TIME $SCRIPT\" # plex-sync nightly"
  cru d plexsync 2>/dev/null
  cru a plexsync "$CRON_TIME $SCRIPT"

  S=/jffs/scripts/services-start
  if [ ! -f "$S" ]; then
    printf '#!/bin/sh\n' >"$S"
  fi
  chmod 755 "$S"
  sed -i '/# plex-sync nightly/d' "$S"
  echo "$LINE" >>"$S"

  echo "Scheduled: $CRON_TIME  ->  $SCRIPT"
  echo "Check with: cru l | grep plexsync"
  echo "Logs: $LOG"
}

remove_schedule() {
  cru d plexsync 2>/dev/null
  [ -f /jffs/scripts/services-start ] && sed -i '/# plex-sync nightly/d' /jffs/scripts/services-start
  echo "Schedule removed."
}

case "${1:-run}" in
install)
  install_schedule
  exit 0
  ;;
uninstall)
  remove_schedule
  exit 0
  ;;
update)
  mkdir -p "$BASE"
  update_binary
  exit $?
  ;;
run) ;;
*)
  echo "Usage: $0 [run|install|update|uninstall]"
  exit 1
  ;;
esac

mkdir -p "$BASE" "$PLEX_SYNC_STATE_DIR"

# keep the log from growing forever
if [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 524288 ]; then
  mv -f "$LOG" "$LOG.1"
fi

# one run at a time
if ! mkdir "$LOCK" 2>/dev/null; then
  OLD=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$OLD" ] && kill -0 "$OLD" 2>/dev/null; then
    log "SKIP: previous run (pid $OLD) is still going"
    exit 0
  fi
  rm -rf "$LOCK"
  mkdir "$LOCK" || exit 1
fi
echo $$ >"$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT INT TERM

# install plex-sync if it is missing, otherwise check for a newer release first.
# A failed check is not fatal: the current binary is still used.
if [ "$AUTO_UPDATE" = "1" ] || [ ! -x "$BIN" ]; then
  update_binary
fi
if [ ! -x "$BIN" ]; then
  log "ERROR: plex-sync is not installed and could not be downloaded, giving up (see UPDATE lines above)"
  exit 1
fi

# plex-sync needs Plex's HTTP API to plan, so Plex has to be up
if ! wget -q -T 10 -O /dev/null http://127.0.0.1:32400/identity 2>/dev/null; then
  log "SKIP: Plex is not answering on 127.0.0.1:32400"
  exit 0
fi

log "START: plex-sync sync --yes (live)"

NICE=""
have nice && NICE="nice -n 19"

# $NICE is intentionally unquoted so it expands to nothing or two words
$NICE "$BIN" sync --yes >>"$LOG" 2>&1 &
PID=$!

# watchdog: stop the run if it exceeds MAX_SECONDS
(
  sleep "$MAX_SECONDS"
  kill "$PID" 2>/dev/null
) >/dev/null 2>&1 &
WD=$!

wait "$PID"
RC=$?
kill "$WD" 2>/dev/null

if [ "$RC" -eq 0 ]; then
  log "DONE: ok"
else
  log "DONE: exit code $RC (non-zero is normal when Plex is busy or something is playing; plex-sync writes nothing in that case)"
fi
exit "$RC"
