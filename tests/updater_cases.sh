#!/bin/bash

# shellcheck source=scripts/update.sh
. "$REPO/scripts/update.sh"
APP_DIR="$WORK/update-test/data"
LIBEXEC="$WORK/update-test/installed"
DAEMONS="$WORK/update-test/daemons"
GUI="$WORK/update-test/PlayCap.app"
UPDATE_TEST="$WORK/update-test"
PKG_TEST="$UPDATE_TEST/archive/PlayCap"
mkdir -p "$APP_DIR" "$LIBEXEC" "$DAEMONS" "$GUI" "$PKG_TEST/scripts" "$PKG_TEST/daemon" \
  "$PKG_TEST/PlayCap.app/Contents/MacOS"
printf '%s\n' 'enabled=1' 'repository=joymike/playcap' > "$APP_DIR/update.conf"
chmod 600 "$APP_DIR/update.conf"
printf 'current\n' > "$GUI/old-marker"
printf '12\n' > "$LIBEXEC/VERSION"
printf 'old\n' > "$LIBEXEC/monitor.sh"
for file in config state usage.log play.log play.log.1 remote.conf remote.cursor remote.policy; do
  printf '%s\n' "$file" > "$APP_DIR/$file"
done
chmod 600 "$APP_DIR/remote.conf"
cp -pR "$APP_DIR" "$UPDATE_TEST/original-data"
cp "$REPO"/daemon/*.plist "$PKG_TEST/daemon/"
cp "$REPO"/scripts/{activity.sh,remote_sync.pl,update.sh,update_lock.sh} "$PKG_TEST/scripts/"

# shellcheck source=scripts/update_lock.sh
. "$REPO/scripts/update_lock.sh"
UPDATE_LOCK_DIR="$UPDATE_TEST/lock-dir"
test_update_lock() (
  umask 022
  lock_updates 0 || return 1
  [ "$(stat -f '%u:%Lp' "$UPDATE_LOCK_DIR")" = "$EUID:700" ] || return 1
  [ "$(stat -f '%u:%Lp' "$UPDATE_LOCK_DIR/lock")" = "$EUID:600" ] || return 1
  (exec 9>&-; lock_updates 0)
  [ "$?" = 75 ]
)
test_update_lock
check "update lock is private even with umask 022, and a contender cannot acquire it" "$?"
(lock_updates 0)
check "the update lock can be acquired again after the holder exits" "$?"

own_update_files() { :; }
launchctl() {
  printf '%s\n' "$*" >> "$UPDATE_TEST/launchctl"
}

make_release() {
  local v="$1" status="$2" base="https://github.com/joymike/playcap/releases/download/v$1"
  printf '{"tag_name":"v%s","assets":[{"name":"PlayCap-installer.zip","state":"uploaded","browser_download_url":"%s/PlayCap-installer.zip"},{"name":"SHA256SUMS","state":"uploaded","browser_download_url":"%s/SHA256SUMS"}]}\n' \
    "$v" "$base" "$base" > "$UPDATE_TEST/release.json"
  printf '%s\n' "$v" > "$PKG_TEST/VERSION"
  printf 'new %s\n' "$v" > "$PKG_TEST/scripts/monitor.sh"
  printf '%s\n' "$v" > "$PKG_TEST/PlayCap.app/version-marker"
  if [ "$status" = 0 ]; then
    cp "$REPO/scripts/ctl.sh" "$PKG_TEST/scripts/ctl.sh"
  else
    printf '#!/bin/bash\nexit %s\n' "$status" > "$PKG_TEST/scripts/ctl.sh"
  fi
  printf '#!/bin/bash\nexit 0\n' > "$PKG_TEST/PlayCap.app/Contents/MacOS/PlayCapPanel"
  chmod +x "$PKG_TEST/PlayCap.app/Contents/MacOS/PlayCapPanel"
  rm -f "$UPDATE_TEST/PlayCap-installer.zip"
  (cd "$UPDATE_TEST/archive" && zip -qry ../PlayCap-installer.zip PlayCap)
  (cd "$UPDATE_TEST" && shasum -a 256 PlayCap-installer.zip > SHA256SUMS)
}

curl() {
  local destination
  while [ "$1" != "--output" ]; do shift; done
  destination="$2"
  printf '%s\n' "$3" >> "$UPDATE_TEST/requests"
  [ ! -f "$UPDATE_TEST/offline" ] || return 7
  case "$3" in
    https://api.github.com/repos/joymike/playcap/releases/latest)
      cp "$UPDATE_TEST/release.json" "$destination" ;;
    https://github.com/joymike/playcap/releases/download/*)
      cp "$UPDATE_TEST/${3##*/}" "$destination" ;;
    *) return 1 ;;
  esac
}

touch "$UPDATE_TEST/offline"
update_locked
check "offline update leaves the current version untouched and can retry" \
  "$([ "$(cat "$LIBEXEC/VERSION")" = 12 ] && [ ! -e "$APP_DIR/.update-checked" ] &&
     [ ! -e "$UPDATE_TEST/launchctl" ]; echo $?)"
rm "$UPDATE_TEST/offline"

make_release 9 0
update_locked
check "comparison is numeric and does not download a downgrade" \
  "$([ "$(cat "$LIBEXEC/VERSION")" = 12 ] && [ "$(wc -l < "$UPDATE_TEST/requests" | tr -d ' ')" = 2 ] &&
     [ -f "$APP_DIR/.update-checked" ]; echo $?)"
make_release 13 0
: > "$UPDATE_TEST/requests"
update_locked
check "a recent successful check avoids GitHub requests" "$([ ! -s "$UPDATE_TEST/requests" ]; echo $?)"
rm "$APP_DIR/.update-checked"

printf '%064d  PlayCap-installer.zip\n' 0 > "$UPDATE_TEST/SHA256SUMS"
update_locked
check "checksum mismatch refuses replacement and daemon reload" \
  "$([ "$(cat "$LIBEXEC/VERSION")" = 12 ] && [ ! -e "$UPDATE_TEST/launchctl" ] &&
     grep -q 'Checksum mismatch' "$APP_DIR/update.log"; echo $?)"

make_release 13 0
update_locked
check "new release installs and reloads both daemons" \
  "$([ "$(cat "$LIBEXEC/VERSION")" = 13 ] && grep -qx 'new 13' "$LIBEXEC/monitor.sh" &&
     [ -x "$GUI/Contents/MacOS/PlayCapPanel" ] && [ ! -e "$GUI/old-marker" ] &&
     grep -qx 13 "$GUI/version-marker" && [ -f "$LIBEXEC/update_lock.sh" ] &&
     grep -Fxq "bootstrap system $DAEMONS/$LABEL.plist" "$UPDATE_TEST/launchctl" &&
     grep -Fxq "bootstrap system $DAEMONS/$LABEL.remote.plist" "$UPDATE_TEST/launchctl"; echo $?)"

rm -f "$APP_DIR/.update-checked"
make_release 14 1
: > "$UPDATE_TEST/launchctl"
update_locked
check "failed status self-check restores the previous scripts, app and daemon files" \
  "$([ "$(cat "$LIBEXEC/VERSION")" = 13 ] && grep -qx 'new 13' "$LIBEXEC/monitor.sh" &&
     "$LIBEXEC/ctl.sh" status --raw >/dev/null && [ -x "$GUI/Contents/MacOS/PlayCapPanel" ] &&
     grep -qx 13 "$GUI/version-marker" &&
     [ "$(grep -Fxc "bootstrap system $DAEMONS/$LABEL.plist" "$UPDATE_TEST/launchctl")" = 2 ] &&
     grep -q 'Previous installation restored' "$APP_DIR/update.log"; echo $?)"

preserved=0
for file in config state usage.log play.log play.log.1 remote.conf remote.cursor remote.policy; do
  cmp -s "$APP_DIR/$file" "$UPDATE_TEST/original-data/$file" || preserved=1
done
check "update and rollback preserve local data and root-only credential permissions" \
  "$([ "$preserved" = 0 ] && [ "$(stat -f '%u:%Lp' "$APP_DIR/remote.conf")" = "$EUID:600" ]; echo $?)"

sed -i '' 's/^enabled=1$/enabled=0/' "$APP_DIR/update.conf"
: > "$UPDATE_TEST/requests"
update_locked
check "opt-out skips all release requests" "$([ ! -s "$UPDATE_TEST/requests" ]; echo $?)"
