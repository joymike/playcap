#!/bin/bash
# PlayCap uninstaller
# Usage: sudo ./uninstall.sh           (keeps the usage history log)
#        sudo ./uninstall.sh --purge   (removes everything)
set -u

APP_DIR="/Library/Application Support/PlayCap"
LIBEXEC="/usr/local/libexec/playcap"
PLIST="/Library/LaunchDaemons/com.nabehiro.playcap.plist"
REMOTE_PLIST="/Library/LaunchDaemons/com.nabehiro.playcap.remote.plist"
UPDATE_PLIST="/Library/LaunchDaemons/com.nabehiro.playcap.update.plist"

if [ "$(id -u)" != "0" ]; then
  echo "Error: please run with sudo: sudo ./uninstall.sh"
  echo "エラー: sudo を付けて実行してください: sudo ./uninstall.sh"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
UPDATE_LOCK_SRC="$SCRIPT_DIR/scripts/update_lock.sh"
[ -f "$UPDATE_LOCK_SRC" ] || UPDATE_LOCK_SRC="$SCRIPT_DIR/update_lock.sh"
# shellcheck source=scripts/update_lock.sh
. "$UPDATE_LOCK_SRC" || exit 1
lock_updates 15 || { echo "Cannot acquire the PlayCap update lock." >&2; exit 1; }
launchctl bootout system "$UPDATE_PLIST" 2>/dev/null || true
launchctl bootout system "$PLIST" 2>/dev/null || true
launchctl bootout system "$REMOTE_PLIST" 2>/dev/null || true
rm -f "$PLIST" "$REMOTE_PLIST" "$UPDATE_PLIST"
rm -f /usr/local/bin/playcap
rm -rf "$LIBEXEC"
rm -rf "/Applications/PlayCap.app"

if [ "${1:-}" = "--purge" ]; then
  rm -rf "$APP_DIR"
  echo "Uninstalled (settings and history removed) / 完全に削除しました"
else
  rm -f "$APP_DIR/config" "$APP_DIR/state" "$APP_DIR/state.tmp" "$APP_DIR/daemon.log"
  rm -f "$APP_DIR/play.log" "$APP_DIR/play.log.1"
  rm -f "$APP_DIR/remote.conf" "$APP_DIR/remote.cursor" "$APP_DIR/remote.policy" "$APP_DIR"/.remote-*
  rm -rf "$APP_DIR"/.update.* "$APP_DIR/.update-checked" "$APP_DIR/update.conf" "$APP_DIR/update.log"
  echo "Uninstalled. Diagnostic logs removed; usage history kept at $APP_DIR/usage.log (use --purge to remove)"
  echo "アンインストール完了（診断ログを削除し、使用履歴は残しました。不要なら --purge で実行）"
fi
