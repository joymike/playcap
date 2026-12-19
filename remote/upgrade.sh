#!/bin/bash
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
unset PLAYCAP_DIR
umask 077

app_dir="/Library/Application Support/PlayCap"
repo=joymike/playcap
project=https://zubhicpyijwppqzwjbni.supabase.co
dashboard=https://joymike.github.io/playcap/
archive=PlayCap-installer.zip
remote_config="$app_dir/remote.conf"

die() { printf 'PlayCap upgrade: %s\n' "$*" >&2; exit 1; }
fetch() {
  curl -q --fail --silent --show-error --location --max-redirs 5 \
    --proto "$1" --proto-redir '=https' --connect-timeout 10 --max-time 120 \
    --max-filesize "$2" --output "$4" "$3"
}
setting() { sed -n "s/^$1=//p" "$2"; }

[ "$EUID" = 0 ] || die "Run this script with sudo."
[ -f "$app_dir/config" ] || die "No existing PlayCap config; no changes made."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [ -e "$remote_config" ] || [ -L "$remote_config" ]; then
  [ ! -L "$remote_config" ] && [ -f "$remote_config" ] &&
    [ "$(stat -f '%u:%Lp' "$remote_config")" = '0:600' ] &&
    [ "$(setting url "$remote_config")" = "$project" ] &&
    [[ "$(setting anon_key "$remote_config")" =~ ^[A-Za-z0-9_.-]+$ ]] &&
    [[ "$(setting device_secret "$remote_config")" =~ ^[a-f0-9]{64}$ ]] ||
    die "Existing remote configuration is invalid or points to another project; no changes made."
  new_pairing=0
else
  new_pairing=1
  fetch '=https' 1048576 "$dashboard" "$work/dashboard.html"
  grep -Fq "url: '$project'" "$work/dashboard.html" || die "Dashboard project does not match."
  key=$(sed -nE "s/^[[:space:]]*key: '([A-Za-z0-9_.-]+)'[,]?[[:space:]]*$/\1/p" "$work/dashboard.html")
  [[ "$key" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Could not read the dashboard publishable key."
fi

printf 'Downloading the PlayCap installer and checksum…\n' >&2
tag=
protocol='=https'
if [ -n "${PLAYCAP_UPGRADE_ZIP_URL:-}" ]; then
  zip_url="$PLAYCAP_UPGRADE_ZIP_URL"
  case "$zip_url" in
    https://*) ;;
    file:///*) protocol='=file' ;;
    *) die "Test ZIP URL must start with https:// or file:///." ;;
  esac
else
  fetch '=https' 1048576 "https://api.github.com/repos/$repo/releases/latest" "$work/release.json" ||
    die "No published PlayCap release could be downloaded."
  tag=$(/usr/bin/perl -MJSON::PP -0777 -e '
    my $release = decode_json(<STDIN>);
    exit 1 if $release->{draft} || $release->{prerelease};
    print $release->{tag_name} // "";
  ' < "$work/release.json")
  [[ "$tag" =~ ^v[1-9][0-9]{0,11}$ ]] || die "The latest release is not a versioned installer."
  zip_url="https://github.com/$repo/releases/download/$tag/$archive"
fi
fetch "$protocol" 4096 "${zip_url%/*}/SHA256SUMS" "$work/SHA256SUMS"
fetch "$protocol" 104857600 "$zip_url" "$work/$archive"
expected=$(awk '/^[a-f0-9]+  PlayCap-installer\.zip$/ {print $1}' "$work/SHA256SUMS")
actual=$(shasum -a 256 "$work/$archive")
[[ "$expected" =~ ^[a-f0-9]{64}$ && "${actual%% *}" = "$expected" ]] ||
  die "Installer checksum mismatch; no changes made."

tar -xf "$work/$archive" -C "$work"
version=$(cat "$work/PlayCap/VERSION")
[[ "$version" =~ ^(0|[1-9][0-9]{0,11})$ && ( -z "$tag" || "$tag" = "v$version" ) ]] ||
  die "Unexpected installer version; no changes made."
libexec=/usr/local/libexec/playcap
if [ -f "$libexec/VERSION" ]; then
  installed=$(cat "$libexec/VERSION")
  [[ "$installed" =~ ^(0|[1-9][0-9]{0,11})$ ]] && (( version >= installed )) ||
    die "Refusing to replace the installed version with an older one."
fi
printf 'Installing PlayCap v%s without changing limits or the monitored account…\n' "$version" >&2
/bin/bash -p "$work/PlayCap/install.sh" --upgrade </dev/null >&2 ||
  die "Installation failed. Make sure the release supports --upgrade."

if [ "$new_pairing" = 1 ] && [ ! -e "$remote_config" ]; then
  secret=$(openssl rand -hex 32)
  printf '%s\n' "$project" "$key" "$secret" | "$libexec/ctl.sh" remote setup >&2
  unset secret
fi

for daemon in com.nabehiro.playcap com.nabehiro.playcap.remote com.nabehiro.playcap.update; do
  launchctl print "system/$daemon" >/dev/null || die "Daemon is not loaded: $daemon"
done
[ "$(setting enabled "$app_dir/update.conf")" = 1 ] || die "The automatic updater is not enabled."
[ "$(stat -f '%u:%Lp' "$remote_config")" = '0:600' ] || die "Incorrect pairing file permissions."
secret=$(setting device_secret "$remote_config")
[[ "$secret" =~ ^[a-f0-9]{64}$ ]] || die "Pairing was not configured."
printf 'Upgrade complete. Pairing hash (register this in Supabase):\n' >&2
printf '%s' "$secret" | shasum -a 256 | cut -d ' ' -f 1
