#!/bin/sh
# One-shot native Plex Media Server install for Asuswrt-Merlin + Entware (aarch64).
# Run in the router shell over SSH.
#
# Usage:
#   sh plex-media-server.sh                 # auto-detect the arm64 .deb from plex.tv
#   sh plex-media-server.sh "<deb url>"     # or pass the link yourself
#   PLEX_DEB_URL="<deb url>" sh plex-media-server.sh
#   sh plex-media-server.sh --force         # reinstall even if not newer (also: FORCE=1)
#
# If Plex is already installed, the script only continues when the version it
# is about to install is newer. Same or older versions are refused unless --force.
#
# Re-running upgrades the program files and keeps your library/settings
# (they live in /opt/var/plex, separate from the program in /opt/plex/server).

grep -q "$(printf '\r')" "$0" 2>/dev/null && printf '%s\n' "ERROR: Windows (CRLF) line endings. Fix with: sed -i 's/\\r\$//' $0   then run it again" >&2 && exit 1

PATH=/opt/bin:/opt/sbin:/sbin:/bin:/usr/sbin:/usr/bin
set -u

APP_DIR=/opt/plex/server
DATA_DIR=/opt/var/plex
INIT=/opt/etc/init.d/S97plex
TMP_DIR=/opt/tmp/plex-install
API=https://plex.tv/api/downloads/5.json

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

die() {
  echo "ERROR: $*" >&2
  rm -rf "$TMP_DIR"
  exit 1
}

# version of the Plex that is installed now, read from Plex's own log (empty if
# none or unknown). Plex writes "Plex Media Server v1.42.2.10156-..." at the top of
# its log every time it starts; the newest log is checked first, then the previous one.
installed_version() {
  [ -e "$APP_DIR/Plex Media Server" ] || return 0
  _logdir="$DATA_DIR/Plex Media Server/Logs"
  for _f in "Plex Media Server.log" "Plex Media Server.1.log"; do
    [ -f "$_logdir/$_f" ] || continue
    _v=$(grep -m1 -o 'Plex Media Server v[0-9][0-9.]*' "$_logdir/$_f" | sed 's/.*v//')
    if [ -n "$_v" ]; then
      echo "$_v"
      return 0
    fi
  done
  return 0
}

# version number out of a package link, e.g. .../plexmediaserver_1.42.2.10156-f737b826c_arm64.deb
url_version() {
  echo "$1" | sed -n 's#.*plexmediaserver_\([0-9][0-9.]*[0-9]\)[-_].*#\1#p' | head -1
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

[ "$(uname -m)" = "aarch64" ] || die "this script is for aarch64 routers only"
[ -d /opt/etc/init.d ] || die "Entware not found (/opt/etc/init.d missing)"

# find opkg even if it is not on the PATH this script sets
for d in /opt/bin /opt/sbin /usr/bin /bin; do
  [ -x "$d/opkg" ] && PATH="$d:$PATH" && break
done
have opkg || die "opkg not found (PATH=$PATH). Check with: ls -l /opt/bin/opkg"

FORCE="${FORCE:-0}"
URL="${PLEX_DEB_URL:-}"
for arg in "$@"; do
  case "$arg" in
  --force) FORCE=1 ;;
  *) URL="$arg" ;;
  esac
done

echo "== Installing Entware packages =="
opkg update
opkg install binutils xz tar gzip wget-ssl ca-certificates patchelf ||
  echo "WARNING: some packages failed to install, continuing..."

if [ -z "$URL" ]; then
  echo "== Looking up the latest arm64 package =="
  URL=$(wget -qO- "$API" | sed 's#\\/#/#g' | grep -o 'https://[^"]*\.deb' |
    grep -iE 'arm64|aarch64' | head -1)
  [ -n "$URL" ] || die "could not find an arm64 .deb automatically. Get the link from plex.tv/media-server-downloads (Linux, ARMv8/ARM64 .deb) and run: sh plex-media-server.sh \"<link>\""
fi
echo "Package: $URL"

NEWVER=$(url_version "$URL")
OLDVER=$(installed_version)
echo "Installed version: ${OLDVER:-none}"
echo "Package version:   ${NEWVER:-unknown}"
if [ -n "$OLDVER" ] && [ "$FORCE" != "1" ]; then
  if [ -z "$NEWVER" ]; then
    echo "WARNING: cannot read a version from the link, so the 'newer' check is skipped."
  elif ! ver_gt "$NEWVER" "$OLDVER"; then
    echo "Plex $OLDVER is already installed and $NEWVER is not newer. Nothing to do."
    echo "(use --force to reinstall anyway)"
    exit 0
  fi
fi

rm -rf "$TMP_DIR"
mkdir -p "$TMP_DIR"
cd "$TMP_DIR" || die "cannot enter $TMP_DIR"

echo "== Downloading =="
wget -O plex.deb "$URL" || die "download failed"
SIZE=$(wc -c <plex.deb)
[ "$SIZE" -gt 5000000 ] || die "download is only $SIZE bytes (expected tens of MB), the link is probably wrong"

echo "== Unpacking =="
ar x plex.deb || die "ar could not read plex.deb (is binutils installed?)"
DATA=$(ls data.tar.* 2>/dev/null | head -1)
[ -n "$DATA" ] || die "no data.tar.* inside the package"
case "$DATA" in
*.xz) tar -xJf "$DATA" || die "extract failed" ;;
*.gz) tar -xzf "$DATA" || die "extract failed" ;;
*) die "unknown archive type: $DATA" ;;
esac
[ -e "usr/lib/plexmediaserver/Plex Media Server" ] || die "Plex Media Server binary not found after unpacking"

echo "== Stopping any running Plex =="
[ -x "$INIT" ] && "$INIT" stop

echo "== Installing to $APP_DIR =="
mkdir -p /opt/plex "$DATA_DIR/tmp"
rm -rf "$APP_DIR.new" "$APP_DIR.old"
mv usr/lib/plexmediaserver "$APP_DIR.new" || die "could not move files into place"
[ -d "$APP_DIR" ] && mv "$APP_DIR" "$APP_DIR.old"
mv "$APP_DIR.new" "$APP_DIR" || die "could not activate the new version"
rm -rf "$APP_DIR.old"

# Plex's helper programs (scanner, transcoder, script host...) are separate
# executables. If one names a dynamic loader that does not exist on this router
# (the firmware's /lib is 32-bit), it fails with "(2) no such file". Point only
# those at the loader Plex ships. Statically linked files and files whose loader
# already exists are left alone, so this normally changes nothing.
echo "== Checking helper programs =="
BUNDLED="$APP_DIR/lib/ld-musl-aarch64.so.1"
if have patchelf && [ -e "$BUNDLED" ]; then
  find "$APP_DIR" -type f -perm -u+x | while IFS= read -r f; do
    [ "$(head -c4 "$f" | tail -c3)" = "ELF" ] || continue
    interp=$(patchelf --print-interpreter "$f" 2>/dev/null) || continue
    [ -n "$interp" ] || continue
    [ -e "$interp" ] && continue
    if patchelf --set-interpreter "$BUNDLED" "$f"; then
      echo "patched loader path: $f"
    else
      echo "WARNING: could not patch $f"
    fi
  done
else
  echo "patchelf or the bundled loader is missing, skipping (only matters if helpers fail with '(2)')"
fi

echo "== Writing $INIT =="
cat >"$INIT" <<'EOF'
#!/bin/sh

PATH=/opt/bin:/opt/sbin:/sbin:/bin:/usr/sbin:/usr/bin

NAME=plex
APP_DIR=/opt/plex/server
DATA_DIR=/opt/var/plex
PIDFILE=/opt/var/run/$NAME.pid
LOG=$DATA_DIR/pms.out

running() {
  [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null
}

# every Plex process still alive (server plus its helpers)
plex_pids() {
  ps w | grep -E '[P]lex (Media Server|Script Host|Plug-in|Tuner|Transcoder|Media Scanner|EAE|DLNA|Relay)|[P]lexScriptHost' | awk '{print $1}'
}

start() {
  if running; then
    echo "$NAME is already running"
    return 0
  fi
  echo "Starting $NAME..."
  mkdir -p "$DATA_DIR/tmp" /opt/var/run
  cd "$APP_DIR" || exit 1
  export LD_LIBRARY_PATH="$APP_DIR/lib"
  export PLEX_MEDIA_SERVER_HOME="$APP_DIR"
  export PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR="$DATA_DIR"
  export PLEX_MEDIA_SERVER_TMPDIR="$DATA_DIR/tmp"
  ulimit -s 3000 2>/dev/null
  nohup ./"Plex Media Server" >"$LOG" 2>&1 &
  echo $! >"$PIDFILE"
}

stop() {
  if running; then
    echo "Stopping $NAME..."
    kill "$(cat "$PIDFILE")" 2>/dev/null
    i=0
    while running && [ $i -lt 45 ]; do
      sleep 1
      i=$((i + 1))
    done
  else
    echo "$NAME is not running"
  fi
  # helpers that outlived the server
  for p in $(plex_pids); do kill "$p" 2>/dev/null; done
  sleep 2
  for p in $(plex_pids); do kill -9 "$p" 2>/dev/null; done
  rm -f "$PIDFILE"
}

case "$1" in
start) start ;;
stop) stop ;;
restart)
  stop
  start
  ;;
status) running && echo "$NAME is running" || echo "$NAME is not running" ;;
*)
  echo "Usage: $0 {start|stop|restart|status}"
  exit 1
  ;;
esac

exit 0
EOF
chmod 755 "$INIT"

rm -rf "$TMP_DIR"

echo "== Starting Plex =="
"$INIT" start

IP=$(nvram get lan_ipaddr 2>/dev/null)
[ -n "$IP" ] || IP="<router-ip>"

echo
echo "Done. The first start can take 5-15 minutes while Plex sets itself up."
echo "Open http://$IP:32400/web (a 503 just means it is still starting)."
echo
echo "Notes:"
echo " - Programs: $APP_DIR    Library and settings: $DATA_DIR"
echo " - Control it with: $INIT {start|stop|restart|status}"
echo " - It starts at boot through Entware (S97plex)."
echo " - To upgrade, re-run this script; your library is kept."
