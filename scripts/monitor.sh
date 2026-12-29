#!/bin/bash
# PlayCap - monitor daemon core
# Runs once per tick (every 30s) from launchd as root.
#
# Testing: set PLAYCAP_DIR to override the data directory and run without root
# (notifications then go to the current session directly).
set -u

APP_DIR="${PLAYCAP_DIR:-/Library/Application Support/PlayCap}"
CONFIG="$APP_DIR/config"
STATE="$APP_DIR/state"
USAGE_LOG="$APP_DIR/usage.log"
PLAY_LOG="$APP_DIR/play.log"
TICK="${PLAYCAP_TICK:-30}"

[ -r "$CONFIG" ] || exit 0
# shellcheck source=scripts/activity.sh
. "$(dirname "$0")/activity.sh"

sample_time=$(date +%s)
tick_time=$(date -r "$sample_time" '+%Y-%m-%dT%H:%M:%S%z')
console_user_active=0
matched=""
front_app=""
last_input=""
charged_sec=0
rule=not-configured
ended=none
status=disabled
used=0
limit_sec=0
pairing=""
if [ -r "$APP_DIR/remote.conf" ]; then
  remote_url=""; remote_secret=""
  while IFS='=' read -r k v; do
    case "$k" in
      url)           remote_url="$v" ;;
      device_secret) remote_secret="$v" ;;
    esac
  done < "$APP_DIR/remote.conf"
  if [ -n "$remote_url" ] && [ -n "$remote_secret" ]; then
    pairing=$(printf '%s\n%s\n' "$remote_url" "$remote_secret" | /usr/bin/shasum -a 256)
    pairing=${pairing%% *}
  fi
fi

write_play_log() (
  umask 077
  local size
  size=$(stat -f %z "$PLAY_LOG" 2>/dev/null) || size=0
  if [ "$size" -ge 2097152 ]; then
    mv -f "$PLAY_LOG" "$PLAY_LOG.1" || return
  fi
  printf '%s %s\n' "$tick_time" "$1" >> "$PLAY_LOG"
)

log_tick() {
  [ "$console_user_active" = 1 ] || [ "${reset_this_tick:-0}" = 1 ] || return 0
  local fields tick_rule="$rule"
  if [ "${reset_this_tick:-0}" = 1 ]; then tick_rule=reset-today; fi
  printf -v fields 'event=tick matched=%q front_app=%q last_input=%s charged_sec=%s rule=%s ended=%s' \
    "${matched:-none}" "${front_app:-unknown}" "${last_input:-unknown}" "$charged_sec" "$tick_rule" "$ended"
  if [ -n "$pairing" ]; then
    fields="pairing=$pairing used_sec=$used limit_sec=$limit_sec limit_off=${limit_off:-0} status=$status idle_sec=${idle_sec:-unknown} $fields"
  fi
  write_play_log "$fields"
}
trap log_tick EXIT

# ---- load config (key=value) ----
enabled=1
weekday_limit_min=120
weekend_limit_min=180
allowed_start="07:00"
allowed_end="21:00"
target_user=""
targets="roblox"
lang="auto"
cpu_threshold=5
input_idle_sec=120
while IFS='=' read -r k v; do
  case "$k" in
    enabled)            enabled="$v" ;;
    weekday_limit_min)  weekday_limit_min="$v" ;;
    weekend_limit_min)  weekend_limit_min="$v" ;;
    allowed_start)      allowed_start="$v" ;;
    allowed_end)        allowed_end="$v" ;;
    target_user)        target_user="$v" ;;
    targets)            targets="$v" ;;
    lang)               lang="$v" ;;
    cpu_threshold)      cpu_threshold="$v" ;;
    input_idle_sec)     input_idle_sec="$v" ;;
  esac
done < "$CONFIG"

active=0
pids=""
if [ -n "$target_user" ] && uid=$(id -u "$target_user" 2>/dev/null); then
  if [ "$enabled" = 1 ]; then
    pids=$(collect_pids "$uid" "$targets")
  fi
  pidlist=${pids//$'\n'/,}
  if [ -n "$pidlist" ]; then
    matched=$(ps -o pid=,comm= -p "$pidlist" 2>/dev/null | awk '
      {pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); sub(/^.*\//, "");
       printf "%s%s:%s", sep, $0, pid; sep=","}')
  fi
  idle_limit=$(parse_idle_limit "$input_idle_sec") || idle_limit=120
  sample_activity "$uid" "$pidlist" "$idle_limit" "$cpu_threshold" && active=1
  if [ -n "$idle_sec" ] && [ "$idle_sec" -le "$sample_time" ]; then
    last_input=$(date -r "$(( sample_time - idle_sec ))" '+%Y-%m-%dT%H:%M:%S%z')
  fi
fi
if [ "$enabled" != 1 ]; then
  rule=disabled
fi

# ---- load state ----
today=${tick_time%%T*}
s_date=""; used=0; bonus=0; warned=0; reset_id=""
if [ -r "$STATE" ]; then
  while IFS='=' read -r k v; do
    case "$k" in
      date)   s_date="$v" ;;
      used)   used="$v" ;;
      bonus)  bonus="$v" ;;
      warned) warned="$v" ;;
      reset_id) reset_id="$v" ;;
    esac
  done < "$STATE"
fi

remote_date=""; remote_bonus=0; limit_off=0
request_id=""; request_outcome=""; reset_day=""; reset_pairing=""
if [ -r "$APP_DIR/remote.policy" ]; then
  while IFS='=' read -r k v; do
    case "$k" in
      date)      remote_date="$v" ;;
      bonus)     remote_bonus="$v" ;;
      limit_off) limit_off="$v" ;;
      id) request_id="$v" ;;
      outcome) request_outcome="$v" ;;
      reset_day) reset_day="$v" ;;
      reset_pairing) reset_pairing="$v" ;;
    esac
  done < "$APP_DIR/remote.policy"
fi
if [ "$remote_date" != "$today" ]; then
  remote_bonus=0; limit_off=0
fi

reset_pending=0
if [ "$request_outcome" = pending ] && [ "$reset_day" = "$today" ] &&
   [ "$reset_day" = "$(date +%F)" ] && [ -n "$pairing" ] && [ "$reset_pairing" = "$pairing" ] &&
   [[ "$request_id" =~ ^[0-9a-f-]{36}$ ]] && [ "$request_id" != "$reset_id" ]; then
  reset_pending=1
fi

# On date change: append yesterday's total to history before replacing state
if [ "$s_date" != "$today" ]; then
  if [ -n "$s_date" ] && { [ "$reset_pending" = 1 ] ||
     { [ "$rule" != "disabled" ] && [ "$rule" != "not-configured" ]; }; }; then
    echo "$s_date used_min=$(( used / 60 ))" >> "$USAGE_LOG" ||
      printf 'PlayCap: could not archive usage for %s\n' "$s_date" >&2
  fi
  used=0; bonus=0; warned=0
fi

dow=$(date -r "$sample_time" +%u)
if [ "$dow" -ge 6 ]; then daily_min=$weekend_limit_min; else daily_min=$weekday_limit_min; fi
limit_sec=$(( 10#${daily_min:-0} * 60 + bonus + remote_bonus ))

save_state() {
  {
    printf 'date=%s\nused=%s\nbonus=%s\nwarned=%s\n' "$today" "$used" "$bonus" "$warned"
    if [ -n "$reset_id" ]; then printf 'reset_id=%s\n' "$reset_id"; fi
  } > "$STATE.tmp" && chmod 644 "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}

reset_this_tick=0
if [ "$reset_pending" = 1 ]; then
  used_before_reset=$used
  used=0
  warned=0
  reset_id=$request_id
  save_state || exit 1
  reset_this_tick=1
  write_play_log "event=reset-today source=remote previous_used_sec=$used_before_reset"
fi

[ "$rule" != "disabled" ] && [ "$rule" != "not-configured" ] || exit 0

hm_to_min() { echo $(( 10#${1%%:*} * 60 + 10#${1##*:} )); }

# Curfew position decides both charging and enforcement, so compute it first.
now_min=$(( 10#$(date +%H) * 60 + 10#$(date +%M) ))
start_min=$(hm_to_min "$allowed_start")
end_min=$(hm_to_min "$allowed_end")
in_curfew=0
if [ "$now_min" -lt "$start_min" ] || [ "$now_min" -ge "$end_min" ]; then
  in_curfew=1
fi

if [ "$active" = 1 ] && [ "$reset_this_tick" = 0 ] && [ "$in_curfew" = 0 ]; then
  if [ "$limit_off" = 1 ]; then
    charged_sec=$TICK
  elif [ "$used" -lt "$limit_sec" ]; then
    charged_sec=$(( limit_sec - used ))
    [ "$charged_sec" -lt "$TICK" ] || charged_sec=$TICK
  fi
  used=$(( used + charged_sec ))
fi

msg() { # $1 = message key
  if [ "$lang" = "ja" ]; then
    case "$1" in
      curfew) echo "いまは使えない時間です（つかえるのは ${allowed_start}〜${allowed_end}）" ;;
      timeup) echo "今日のゲーム時間はおしまい！また明日ね" ;;
      min1)   echo "残り1分！セーブしてね" ;;
      min5)   echo "あと5分でおわりです" ;;
      min10)  echo "あと10分でおわりです" ;;
    esac
  else
    case "$1" in
      curfew) echo "Game time is not allowed right now (allowed: ${allowed_start}-${allowed_end})" ;;
      timeup) echo "Game time is over for today. See you tomorrow!" ;;
      min1)   echo "1 minute left! Save your game now" ;;
      min5)   echo "5 minutes left" ;;
      min10)  echo "10 minutes left" ;;
    esac
  fi
}

notify() { # $1 = message key
  local text loc
  if [ "$lang" = "auto" ]; then
    if [ "$(id -u)" = "$uid" ]; then
      loc=$(probe_timeout defaults read -g AppleLocale 2>/dev/null) || loc=en
    else
      loc=$(probe_timeout launchctl asuser "$uid" sudo -n -u "$target_user" \
        defaults read -g AppleLocale 2>/dev/null) || loc=en
    fi
    case "$loc" in ja*) lang=ja ;; *) lang=en ;; esac
  fi
  text=$(msg "$1")
  if [ "$(id -u)" = "$uid" ]; then
    probe_timeout /usr/bin/osascript -e "display notification \"$text\" with title \"PlayCap\" sound name \"Glass\"" >/dev/null 2>&1 || true
  else
    probe_timeout launchctl asuser "$uid" sudo -n -u "$target_user" \
      /usr/bin/osascript -e "display notification \"$text\" with title \"PlayCap\" sound name \"Glass\"" >/dev/null 2>&1 || true
  fi
}

kill_targets() {
  # Re-collect at kill time: the tick-start snapshot misses processes the game
  # launched since, and a fast restart may already occupy new pids.
  local all
  all=$(printf '%s\n%s\n' "$pids" "$(collect_pids "$uid" "$targets")" | grep . | sort -u)
  # shellcheck disable=SC2086
  [ -z "$all" ] || kill -9 $all 2>/dev/null || true
}

# Enforcement is continuous for the rest of the tick: a killed game that is
# relaunched (by the player, a launcher or a crash restart) must die again
# within seconds, or the cap is unenforceable. Kills are re-verified and
# survivors logged, since a hidden kill failure is otherwise invisible.
enforce_targets() {
  local deadline survivors
  enforce_killed=0
  deadline=$(( sample_time + ${PLAYCAP_ENFORCE_SEC:-$(( TICK - 6 ))} ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    sleep 2
    survivors=$(collect_pids "$uid" "$targets")
    # shellcheck disable=SC2086
    [ -z "$survivors" ] || { enforce_killed=1; kill -9 $survivors 2>/dev/null || true; }
  done
  survivors=$(collect_pids "$uid" "$targets")
  if [ -n "$survivors" ]; then
    write_play_log "event=kill-failed survivors=$(printf '%s' "$survivors" | tr '\n' ',' | sed 's/,$//')"
  fi
}

status=idle
if [ "$now_min" -lt "$start_min" ] || [ "$now_min" -ge "$end_min" ]; then
  status=curfew
elif [ "$limit_off" = 1 ]; then
  status=limit-off
elif [ "$used" -ge "$limit_sec" ]; then
  status=blocked
elif [ "$active" = 1 ]; then
  status=playing
fi
if [ "$status" = curfew ]; then
  ended=curfew
  if [ -n "$pids" ] && [ "$console_user_active" = 1 ]; then
    write_play_log "event=play-ended reason=curfew allowed=$allowed_start-$allowed_end"
  fi
  kill_targets
  save_state
  # Alert only when a game was actually around; an idle machine must not
  # collect a notification on every curfew tick.
  [ -z "$pids" ] || notify curfew
  enforce_targets
  # A game launched mid-tick into an idle tick is killed silently unless
  # the player is told which rule stopped it.
  if [ -z "$pids" ] && [ "$enforce_killed" = 1 ]; then notify curfew; fi
  exit 0
fi

remain=$(( limit_sec - used ))
notice=""
if [ "$status" = blocked ]; then
  ended=daily-limit
  kill_targets
  save_state
  [ -z "$pids" ] || notify timeup
  enforce_targets
  if [ -z "$pids" ] && [ "$enforce_killed" = 1 ]; then notify timeup; fi
  exit 0
elif [ -z "$pids" ]; then
  save_state
  exit 0
else
  remain_curfew=$(( (end_min - now_min) * 60 ))
  if [ "$limit_off" = 1 ] || [ "$active" = 0 ] || [ "$remain_curfew" -lt "$remain" ]; then
    remain=$remain_curfew
  fi
  if [ "$remain" -le 60 ]; then
    if [ "$warned" -lt 3 ]; then notice=min1; warned=3; fi
  elif [ "$remain" -le 300 ]; then
    if [ "$warned" -lt 2 ]; then notice=min5; warned=2; fi
  elif [ "$remain" -le 600 ]; then
    if [ "$warned" -lt 1 ]; then notice=min10; warned=1; fi
  elif [ "$active" = 1 ]; then
    warned=0   # remaining went back up (e.g. bonus added) -> reset warning stage
  fi
fi

save_state
[ -z "$notice" ] || notify "$notice"
exit 0
