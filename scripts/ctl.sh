#!/bin/bash
# PlayCap - settings CLI (also invoked by the GUI)
# Reading (status) works for everyone; changes require root (sudo / admin auth).
set -u

APP_DIR="${PLAYCAP_DIR:-/Library/Application Support/PlayCap}"
CONFIG="$APP_DIR/config"
STATE="$APP_DIR/state"

ctl_path="$0"
if [ -L "$ctl_path" ]; then
  link=$(readlink "$ctl_path")
  case "$link" in
    /*) ctl_path="$link" ;;
    *) ctl_path="$(dirname "$ctl_path")/$link" ;;
  esac
fi
# shellcheck source=scripts/activity.sh
. "$(dirname "$ctl_path")/activity.sh"

usage() {
  cat <<'USAGE'
Usage: playcap <command>

  status                 Show today's usage and current settings
  status --raw           Machine-readable output (used by the GUI)
  enable                 Turn limits ON
  disable                Turn limits OFF
  set-weekday <min>      Set weekday daily limit (minutes)
  set-weekend <min>      Set weekend daily limit (minutes)
  set-curfew <HH:MM> <HH:MM>   Set allowed time window (start end)
  set-input-idle <sec>   Set the recent-input window (minimum 30, default 120 seconds)
  set-targets <patterns> Comma-separated process name patterns (e.g. roblox,minecraft)
  set-lang <auto|ja|en>  Notification language
  add-bonus <min>        Extend today's limit (auto-resets tomorrow)
  remote setup           Set up optional remote reporting and parent controls
  remote off             Stop remote reporting and command sync
  reset-today            Reset today's usage counter
  set-user <name>        Set the monitored macOS account

Commands that change settings require sudo, e.g.: sudo playcap set-weekday 120
USAGE
}

get() { # $1=key $2=file
  grep "^$1=" "$2" 2>/dev/null | head -1 | cut -d= -f2-
}

set_key() { # $1=file $2=key $3=value
  local f="$1" k="$2" v="$3"
  touch "$f"
  if grep -q "^$k=" "$f" 2>/dev/null; then
    sed -i '' "s|^$k=.*|$k=$v|" "$f"
  else
    echo "$k=$v" >> "$f"
  fi
}

need_write() {
  if [ "$(id -u)" != "0" ] && [ ! -w "$CONFIG" ]; then
    echo "Error: this command requires administrator privileges. Run it with sudo." >&2
    exit 1
  fi
}

check_int() { # $1=value $2=name
  case "$1" in
    ''|*[!0-9]*) echo "Error: $2 must be a number of minutes, got '$1'" >&2; exit 1 ;;
  esac
}

check_hhmm() {
  case "$1" in
    [0-2][0-9]:[0-5][0-9]) return 0 ;;
    *) echo "Error: time must be in HH:MM format, got '$1'" >&2; exit 1 ;;
  esac
}

check_targets() {
  case "$1" in
    ''|*[!A-Za-z0-9_,.-]*)
      echo "Error: targets must be comma-separated process name patterns (letters, digits, . _ -), got '$1'" >&2
      exit 1 ;;
  esac
}

# Read today's state (treat stale dates as zero)
read_today_state() {
  today=$(date +%F)
  used=0; bonus=0
  reset_id=$(get reset_id "$STATE")
  if [ "$(get date "$STATE")" = "$today" ]; then
    used=$(get used "$STATE"); used=${used:-0}
    bonus=$(get bonus "$STATE"); bonus=${bonus:-0}
  fi
}

write_today_state() {
  {
    printf 'date=%s\nused=%s\nbonus=%s\nwarned=0\n' "$today" "$1" "$2"
    if [ -n "$reset_id" ]; then printf 'reset_id=%s\n' "$reset_id"; fi
  } > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}

cmd="${1:-status}"
case "$cmd" in
  status)
    enabled=$(get enabled "$CONFIG");           enabled=${enabled:-0}
    weekday=$(get weekday_limit_min "$CONFIG"); weekday=${weekday:-120}
    weekend=$(get weekend_limit_min "$CONFIG"); weekend=${weekend:-180}
    a_start=$(get allowed_start "$CONFIG");     a_start=${a_start:-07:00}
    a_end=$(get allowed_end "$CONFIG");         a_end=${a_end:-21:00}
    t_user=$(get target_user "$CONFIG")
    targets=$(get targets "$CONFIG");           targets=${targets:-roblox}
    lang=$(get lang "$CONFIG");                 lang=${lang:-auto}
    cpu_th=$(get cpu_threshold "$CONFIG");      cpu_th=${cpu_th:-5}
    idle_limit=$(parse_idle_limit "$(get input_idle_sec "$CONFIG")") || idle_limit=120
    read_today_state
    dow=$(date +%u)
    if [ "$dow" -ge 6 ]; then limit_min=$weekend; else limit_min=$weekday; fi
    remote_bonus=0; limit_off=0
    if [ "$(get date "$APP_DIR/remote.policy")" = "$today" ]; then
      remote_bonus=$(get bonus "$APP_DIR/remote.policy"); remote_bonus=${remote_bonus:-0}
      limit_off=$(get limit_off "$APP_DIR/remote.policy"); limit_off=${limit_off:-0}
    fi
    total_bonus=$(( bonus + remote_bonus ))
    limit_sec=$(( 10#$limit_min * 60 + total_bonus ))
    remain_sec=$(( limit_sec - used ))
    [ "$remain_sec" -lt 0 ] && remain_sec=0
    running=0
    if [ -n "$t_user" ]; then
      t_uid=$(id -u "$t_user" 2>/dev/null || echo "")
      if [ -n "$t_uid" ]; then
        pids=$(collect_pids "$t_uid" "$targets")
        if [ -n "$pids" ] && sample_activity "$t_uid" "${pids//$'\n'/,}" "$idle_limit" "$cpu_th"; then
          running=1
        fi
      fi
    fi
    if [ "${2:-}" = "--raw" ]; then
      printf 'enabled=%s\nweekday_limit_min=%s\nweekend_limit_min=%s\nallowed_start=%s\nallowed_end=%s\ntarget_user=%s\ntargets=%s\nlang=%s\ninput_idle_sec=%s\ndate=%s\nused_sec=%s\nbonus_sec=%s\nlimit_today_min=%s\nremain_sec=%s\nrunning=%s\n' \
        "$enabled" "$weekday" "$weekend" "$a_start" "$a_end" "$t_user" "$targets" "$lang" \
        "$idle_limit" "$today" "$used" "$total_bonus" "$(( limit_sec / 60 ))" "$remain_sec" "$running"
      printf 'daily_limit_off=%s\n' "$limit_off"
    else
      if [ "$enabled" = "1" ]; then state_txt="ON"; else state_txt="OFF"; fi
      if [ "$running" = "1" ]; then run_txt="running"; else run_txt="not running"; fi
      echo "Limits          : $state_txt"
      echo "Monitored user  : ${t_user:-(not set)}"
      echo "Monitored apps  : $targets ($run_txt)"
      if [ "$limit_off" = 1 ]; then
        echo "Today           : $(( used / 60 ))min used (daily cap off; curfew still applies)"
      else
        echo "Today           : $(( used / 60 ))min used / $(( limit_sec / 60 ))min limit ($(( remain_sec / 60 ))min left)"
      fi
      echo "Limits config   : weekday ${weekday}min / weekend ${weekend}min"
      echo "Allowed hours   : ${a_start}-${a_end}"
      echo "Input idle      : ${idle_limit}s"
      echo "Language        : $lang"
      [ "$total_bonus" -gt 0 ] && echo "Today's bonus   : +$(( total_bonus / 60 ))min"
    fi
    ;;
  enable)
    need_write; set_key "$CONFIG" enabled 1; echo "Limits turned ON" ;;
  disable)
    need_write; set_key "$CONFIG" enabled 0; echo "Limits turned OFF" ;;
  set-weekday)
    need_write; check_int "${2:-}" "weekday limit"
    set_key "$CONFIG" weekday_limit_min "$2"; echo "Weekday limit set to $2 min" ;;
  set-weekend)
    need_write; check_int "${2:-}" "weekend limit"
    set_key "$CONFIG" weekend_limit_min "$2"; echo "Weekend limit set to $2 min" ;;
  set-curfew)
    need_write; check_hhmm "${2:-}"; check_hhmm "${3:-}"
    set_key "$CONFIG" allowed_start "$2"
    set_key "$CONFIG" allowed_end "$3"
    echo "Allowed hours set to $2-$3" ;;
  set-input-idle)
    need_write
    idle_limit=$(parse_idle_limit "${2:-}") || {
      echo "Error: input idle must be 30–999999999 seconds" >&2
      exit 1
    }
    set_key "$CONFIG" input_idle_sec "$idle_limit"
    echo "Input idle set to $idle_limit seconds" ;;
  set-targets)
    need_write; check_targets "${2:-}"
    set_key "$CONFIG" targets "$2"; echo "Monitored apps set to: $2" ;;
  set-lang)
    need_write
    case "${2:-}" in
      auto|ja|en) set_key "$CONFIG" lang "$2"; echo "Language set to $2" ;;
      *) echo "Error: lang must be auto, ja, or en" >&2; exit 1 ;;
    esac ;;
  add-bonus)
    need_write; check_int "${2:-}" "bonus minutes"
    read_today_state
    # Rewrite state as today's (prevents the bonus being wiped by the daily reset)
    write_today_state "$used" "$(( bonus + $2 * 60 ))"
    chmod 644 "$STATE" 2>/dev/null
    echo "Extended today's limit by $2 min" ;;
  remote)
    if [ "$(id -u)" != 0 ]; then
      echo "Error: run this command with sudo." >&2
      exit 1
    fi
    case "${2:-}" in
      setup)
        printf 'Supabase project URL (https://….supabase.co): '
        IFS= read -r url || exit 1
        printf 'Supabase publishable or anon key: '
        IFS= read -r anon_key || exit 1
        printf 'Device secret (64 lowercase hex characters): '
        IFS= read -rs device_secret || exit 1
        printf '\n'
        if ! [[ "$url" =~ ^https://[a-z0-9-]+\.supabase\.co$ &&
                "$anon_key" =~ ^[A-Za-z0-9_.-]+$ &&
                "$device_secret" =~ ^[0-9a-f]{64}$ ]]; then
          echo "Error: invalid project URL, key or device secret." >&2
          exit 1
        fi
        umask 077
        remote_tmp=$(mktemp "$APP_DIR/.remote-XXXXXXXX") || exit 1
        trap 'rm -f "$remote_tmp"' EXIT
        printf 'url=%s\nanon_key=%s\ndevice_secret=%s\n' "$url" "$anon_key" "$device_secret" > "$remote_tmp" &&
          mv -f "$remote_tmp" "$APP_DIR/remote.conf" || exit 1
        echo "Remote sync configured. Check the dashboard when the monitored user is active on the Mac." ;;
      off)
        rm -f "$APP_DIR/remote.conf" || exit 1
        echo "Remote sync is off. Saved defaults remain; today's changes still reset at midnight." ;;
      *) usage; exit 1 ;;
    esac ;;
  reset-today)
    need_write
    read_today_state
    write_today_state 0 "$bonus"
    chmod 644 "$STATE" 2>/dev/null
    echo "Today's usage counter reset" ;;
  set-user)
    need_write
    if ! id -u "${2:-}" >/dev/null 2>&1; then
      echo "Error: user '${2:-}' not found" >&2; exit 1
    fi
    set_key "$CONFIG" target_user "$2"; echo "Monitored user set to '$2'" ;;
  -h|--help|help)
    usage ;;
  *)
    usage; exit 1 ;;
esac
