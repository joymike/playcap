#!/bin/bash
set -u

APP_DIR="/Library/Application Support/PlayCap"
LIBEXEC="/usr/local/libexec/playcap"
DAEMONS="/Library/LaunchDaemons"
GUI="/Applications/PlayCap.app"
LABEL=com.nabehiro.playcap

version_ok() {
  [[ "$1" =~ ^(0|[1-9][0-9]{0,11})$ ]]
}

log_update() {
  printf '%s %s\n' "$(date '+%F %T %z')" "$*" >> "$APP_DIR/update.log"
}

fetch() {
  curl -q --silent --show-error --fail --location --max-redirs 5 \
    --proto '=https' --proto-redir '=https' --connect-timeout 8 --max-time 120 \
    --max-filesize "$3" --output "$2" "$1" 2>/dev/null
}

release_version() {
  /usr/bin/perl -MJSON::PP -0777 -e '
    my $repo = shift @ARGV;
    my $release = decode_json(<STDIN>);
    my $tag = $release->{tag_name};
    exit 1 unless defined $tag && $tag =~ /\Av(0|[1-9][0-9]{0,11})\z/
      && !$release->{draft} && !$release->{prerelease};
    for my $name ("PlayCap-installer.zip", "SHA256SUMS") {
      my @assets = grep { $_->{name} eq $name } @{$release->{assets}};
      exit 1 unless @assets == 1 && $assets[0]{state} eq "uploaded" &&
        $assets[0]{browser_download_url} eq "https://github.com/$repo/releases/download/$tag/$name";
    }
    print substr($tag, 1);
  ' "$1" < "$2" 2>/dev/null
}

stop_daemons() {
  local label
  for label in "$LABEL.remote" "$LABEL"; do
    if launchctl print "system/$label" >/dev/null 2>&1; then
      launchctl bootout "system/$label" || return 1
    fi
  done
}

start_daemons() {
  local label failed=0
  for label in "$LABEL" "$LABEL.remote"; do
    launchctl bootstrap system "$DAEMONS/$label.plist" &&
      launchctl print "system/$label" >/dev/null || failed=1
  done
  return "$failed"
}

own_update_files() {
  chown -R root:wheel "$@"
}

apply_release() {
  local pkg="$1" i mode
  for ((i=0; i<${#sources[@]}-1; i++)); do
    case "${sources[i]}" in
      scripts/activity.sh|scripts/remote_sync.pl|scripts/update_lock.sh|daemon/*|VERSION) mode=644 ;;
      *) mode=755 ;;
    esac
    install -S -m "$mode" "$pkg/${sources[i]}" "${destinations[i]}" &&
      own_update_files "${destinations[i]}" || return 1
  done
  rm -rf "$GUI" && mv "$work/gui" "$GUI" &&
    start_daemons && "$LIBEXEC/ctl.sh" status --raw >/dev/null
}

finish_update() {
  local rc=$? i failed=0
  trap - EXIT
  trap '' HUP INT TERM
  if [ "$replacing" = 1 ]; then
    log_update "Upgrade failed; restoring the previous installation."
    stop_daemons || failed=1
    for ((i=0; i<${#destinations[@]}; i++)); do
      rm -rf "${destinations[i]}" || failed=1
      if [ -e "$work/backup/$i" ]; then
        cp -pR "$work/backup/$i" "${destinations[i]}" || failed=1
      fi
    done
    start_daemons || failed=1
    if [ "$failed" = 1 ]; then
      log_update "Rollback incomplete. Previous files retained in $work/backup."
      exit 1
    fi
    log_update "Previous installation restored."
  fi
  rm -rf "$work"
  exit "$rc"
}

update_locked() (
  local config="$APP_DIR/update.conf" repo installed stamp now latest base actual expected path i
  local work replacing=0
  local -a sources destinations
  [ -f "$config" ] && [ ! -L "$config" ] &&
    [ "$(stat -f '%u:%Lp' "$config")" = "$EUID:600" ] &&
    grep -qx 'enabled=1' "$config" || return 0
  repo=$(sed -n 's/^repository=//p' "$config")
  [[ "$repo" =~ ^[A-Za-z0-9_-]+/[A-Za-z0-9_-]+$ ]] || return 1
  installed=$(cat "$LIBEXEC/VERSION") && version_ok "$installed" || return 1
  stamp=$(cat "$APP_DIR/.update-checked" 2>/dev/null || true)
  now=$(date +%s)
  if version_ok "$stamp" && (( now >= stamp && now - stamp < 14400 )); then
    return 0
  fi

  work=$(mktemp -d "$APP_DIR/.update.XXXXXXXX") || return 1
  trap finish_update EXIT
  trap 'exit 1' HUP INT TERM
  fetch "https://api.github.com/repos/$repo/releases/latest" "$work/release.json" 1048576 || return 0
  if ! latest=$(release_version "$repo" "$work/release.json"); then
    log_update "No valid installer release metadata."
    return 0
  fi
  if (( latest <= installed )); then
    printf '%s\n' "$now" > "$APP_DIR/.update-checked"
    return 0
  fi
  base="https://github.com/$repo/releases/download/v$latest"
  fetch "$base/SHA256SUMS" "$work/SHA256SUMS" 4096 &&
    fetch "$base/PlayCap-installer.zip" "$work/installer.zip" 104857600 || return 0
  expected=$(awk '/^[a-f0-9]+  PlayCap-installer\.zip$/ {print $1}' "$work/SHA256SUMS")
  actual=$(shasum -a 256 "$work/installer.zip") || return 1
  if [[ ! "$expected" =~ ^[a-f0-9]{64}$ ]] || [ "${actual%% *}" != "$expected" ]; then
    log_update "Checksum mismatch for v$latest; installation unchanged."
    return 1
  fi

  sources=(scripts/activity.sh scripts/monitor.sh scripts/ctl.sh scripts/remote_sync.pl
    scripts/update.sh scripts/update_lock.sh daemon/"$LABEL.plist" daemon/"$LABEL.remote.plist"
    daemon/"$LABEL.update.plist" VERSION PlayCap.app)
  destinations=("$LIBEXEC/activity.sh" "$LIBEXEC/monitor.sh" "$LIBEXEC/ctl.sh" "$LIBEXEC/remote_sync.pl"
    "$LIBEXEC/update.sh" "$LIBEXEC/update_lock.sh" "$DAEMONS/$LABEL.plist" "$DAEMONS/$LABEL.remote.plist"
    "$DAEMONS/$LABEL.update.plist" "$LIBEXEC/VERSION" "$GUI")
  mkdir -p "$work/extract" "$work/backup" || return 1
  if ! tar -xf "$work/installer.zip" -C "$work/extract" -- "${sources[@]/#/PlayCap/}"; then
    log_update "Cannot extract v$latest; installation unchanged."
    return 1
  fi
  local pkg="$work/extract/PlayCap"
  for path in "${sources[@]:0:${#sources[@]}-1}"; do
    [ -f "$pkg/$path" ] && [ ! -L "$pkg/$path" ] || return 1
  done
  [ "$(cat "$pkg/VERSION")" = "$latest" ] &&
    [ -x "$pkg/PlayCap.app/Contents/MacOS/PlayCapPanel" ] &&
    [ -z "$(find "$pkg" ! -type d ! -type f -print)" ] &&
    plutil -lint -- "$pkg/daemon/"*.plist >/dev/null || return 1

  cp -pR "$pkg/PlayCap.app" "$work/gui" &&
    own_update_files "$work/gui" && chmod -R go-w "$work/gui" || return 1
  for ((i=0; i<${#destinations[@]}; i++)); do
    if [ -e "${destinations[i]}" ]; then
      cp -pR "${destinations[i]}" "$work/backup/$i" || return 1
    fi
  done

  log_update "Updating PlayCap from v$installed to v$latest."
  replacing=1
  stop_daemons && apply_release "$pkg" || return 1
  replacing=0
  log_update "PlayCap v$latest installed."
  printf '%s\n' "$now" > "$APP_DIR/.update-checked"
)

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  [ "$EUID" = 0 ] || exit 1
  export PATH=/usr/bin:/bin:/usr/sbin:/sbin
  unset PLAYCAP_DIR
  umask 077
  # shellcheck source=scripts/update_lock.sh
  . "$LIBEXEC/update_lock.sh" || exit 1
  if lock_updates 0; then
    update_locked
  else
    result=$?
    [ "$result" = 75 ] || exit "$result"
  fi
fi
