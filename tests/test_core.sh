#!/bin/bash
# PlayCap core logic tests - run WITHOUT root using PLAYCAP_DIR override.
# Fake game processes are compiled locally (copies of system binaries get
# SIGKILLed by AMFI on Apple Silicon, so never use cp /bin/sleep).
set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK=$(mktemp -d)
trap 'pkill -9 -U "$(id -u)" -i fakegame 2>/dev/null; kill -9 ${FAKE_PIDS:-} 2>/dev/null; rm -rf "$WORK"' EXIT

export PLAYCAP_DIR="$WORK/data"
export PLAYCAP_TICK=30
# Keep the post-kill enforcement watch short so enforcement tests stay fast.
export PLAYCAP_ENFORCE_SEC=5

# Keep the original CPU-path tests independent of this Mac's console state.
export TEST_CONSOLE_UID TEST_HID_IDLE_NS="" TEST_LOCK="" TEST_SESSION="" TEST_BONUS_CTL=""
TEST_CONSOLE_UID=$(id -u)
stat() {
  if [ "${3:-}" = "/dev/console" ]; then printf '%s\n' "$TEST_CONSOLE_UID"
  else command stat "$@"; fi
}
ioreg() {
  case "$*" in
    *HIDIdleTime*) [ -z "$TEST_HID_IDLE_NS" ] || printf '"HIDIdleTime" = %s\n' "$TEST_HID_IDLE_NS" ;;
    *Root*)        [ -z "$TEST_LOCK" ] || printf '"IOConsoleLocked" = %s\n' "$TEST_LOCK" ;;
  esac
}
export -f stat ioreg

MON="$REPO/scripts/monitor.sh"
CTL="$REPO/scripts/ctl.sh"

pass=0; fail=0
check() { # $1=description $2=condition(0=OK)
  if [ "$2" = "0" ]; then echo "  PASS: $1"; pass=$((pass+1));
  else echo "  FAIL: $1"; fail=$((fail+1)); fi
}

mkdir -p "$PLAYCAP_DIR" "$WORK/bin"
printf '%s\n' '#!/bin/bash' \
  '[ -z "$TEST_BONUS_CTL" ] || bash "$TEST_BONUS_CTL" add-bonus 30 >/dev/null' \
  'printf "%s\n" "$TEST_SESSION"' > "$WORK/bin/osascript"
chmod +x "$WORK/bin/osascript"
export PATH="$WORK/bin:$PATH"

# Fake game binaries (self-compiled; copies of system binaries get AMFI-killed).
# "active" fakes spin the CPU (= real gameplay), "idle" fakes just sleep
# (= Roblox's tray-resident "RobloxPlayer -launchToTray" after the window closes).
printf 'int main(void){ volatile unsigned long i=0; for(;;){ i++; } return 0; }\n' > "$WORK/spin.c"
printf '#include <unistd.h>\nint main(void){ sleep(600); return 0; }\n' > "$WORK/idle.c"
mkdir -p "$WORK/active" "$WORK/idle"
clang -o "$WORK/active/RobloxPlayer" "$WORK/spin.c"
cp "$WORK/active/RobloxPlayer" "$WORK/active/MinecraftGame"
cp "$WORK/active/RobloxPlayer" "$WORK/active/PlayCapPanel"
clang -o "$WORK/idle/RobloxPlayer" "$WORK/idle.c"

FAKE_PIDS=""
start_active() { # $1=binary name -> sets LAST_PID
  "$WORK/active/$1" &
  LAST_PID=$!
  FAKE_PIDS="$FAKE_PIDS $LAST_PID"
  sleep 1    # let %cpu accumulate so the activity check registers it
}
start_idle() { # $1=binary name -> sets LAST_PID
  "$WORK/idle/$1" &
  LAST_PID=$!
  FAKE_PIDS="$FAKE_PIDS $LAST_PID"
  sleep 0.3
}
stop_all() { kill -9 $FAKE_PIDS 2>/dev/null; FAKE_PIDS=""; sleep 0.2; true; }

get_state() { grep "^$1=" "$PLAYCAP_DIR/state" | cut -d= -f2; }

write_config() { # $1=extra lines (optional)
  cat > "$PLAYCAP_DIR/config" <<EOF
enabled=1
weekday_limit_min=120
weekend_limit_min=180
allowed_start=00:00
allowed_end=23:59
lang=en
target_user=$(whoami)
targets=roblox
EOF
  [ -n "${1:-}" ] && echo "$1" >> "$PLAYCAP_DIR/config"
  true
}

echo "=== Test 1: counts while game is running ==="
write_config
start_active RobloxPlayer; RB_PID=$LAST_PID
bash "$MON"; bash "$MON"; bash "$MON"
used=$(get_state used)
check "3 ticks -> used=90 (got: $used)" "$([ "$used" = "90" ]; echo $?)"
check "3 charged tick entries include process, front app and input fields" \
  "$([ "$(grep -Ec "event=tick matched=RobloxPlayer:$RB_PID front_app=.+ last_input=.+ charged_sec=30 rule=cpu-fallback ended=none$" "$PLAYCAP_DIR/play.log")" = "3" ]; echo $?)"
kill -0 "$RB_PID" 2>/dev/null
check "process survives under the limit" "$?"

echo "=== Test 2: console activity is logged without charging when the game is stopped ==="
stop_all
TEST_SESSION="$$|unknown|yes|no|Finder" bash "$MON"
used=$(get_state used)
check "used stays 90 (got: $used)" "$([ "$used" = "90" ]; echo $?)"
tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'event=tick matched=none front_app=Finder .*charged_sec=0 rule=not-running ended=none$'
check "stopped tick records the monitored user's front app without a charge" "$?"
before_log=$(cksum < "$PLAYCAP_DIR/play.log")
TEST_CONSOLE_UID=0 bash "$MON"
TEST_CONSOLE_UID="" bash "$MON"
check "no tick is logged with no console user or an unknown console owner" \
  "$([ "$(cksum < "$PLAYCAP_DIR/play.log")" = "$before_log" ]; echo $?)"

echo "=== Test 3: killed when over the limit ==="
start_active RobloxPlayer; RB_PID=$LAST_PID
sed -i '' 's/^used=.*/used=7180/' "$PLAYCAP_DIR/state"
bash "$MON"   # +30 -> 7210 > 7200 -> kill
sleep 0.5
kill -0 "$RB_PID" 2>/dev/null
check "killed over the limit" "$([ "$?" != "0" ]; echo $?)"

echo "=== Test 4: warning stage transitions ==="
rm -f "$PLAYCAP_DIR/state"
start_active RobloxPlayer
bash "$MON"
w=$(get_state warned)
check "plenty left -> warned=0 (got: $w)" "$([ "$w" = "0" ]; echo $?)"
sed -i '' 's/^used=.*/used=6630/' "$PLAYCAP_DIR/state"
bash "$MON"  # used=6660, remain=540s (9min) -> 10min band
w=$(get_state warned)
check "9min left -> warned=1 (got: $w)" "$([ "$w" = "1" ]; echo $?)"
sed -i '' 's/^used=.*/used=6960/' "$PLAYCAP_DIR/state"
bash "$MON"  # used=6990, remain=210s -> 5min band
w=$(get_state warned)
check "3.5min left -> warned=2 (got: $w)" "$([ "$w" = "2" ]; echo $?)"
stop_all

echo "=== Test 5: killed outside allowed hours ==="
rm -f "$PLAYCAP_DIR/state"
write_config
sed -i '' 's/^allowed_end=.*/allowed_end=00:01/' "$PLAYCAP_DIR/config"
start_active RobloxPlayer; RB_PID=$LAST_PID
bash "$MON"
sleep 0.5
kill -0 "$RB_PID" 2>/dev/null
check "killed outside curfew window" "$([ "$?" != "0" ]; echo $?)"
grep -q 'event=play-ended reason=curfew allowed=00:00-00:01$' "$PLAYCAP_DIR/play.log"
check "curfew enforcement is logged separately" "$?"
tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q "event=tick matched=RobloxPlayer:$RB_PID .*charged_sec=0 rule=cpu-fallback ended=curfew$"
check "curfew tick ends play without charging" "$?"
check "curfew tick leaves usage untouched" "$([ "$(get_state used)" = "0" ]; echo $?)"
stop_all

echo "=== Test 5b: usage never charges past the daily cap ==="
rm -f "$PLAYCAP_DIR/state"
write_config
start_active RobloxPlayer; RB_PID=$LAST_PID
bash "$MON"
sed -i '' 's/^used=.*/used=7190/' "$PLAYCAP_DIR/state"
bash "$MON"
check "final tick before the cap clamps to the remaining 10 seconds" \
  "$([ "$(get_state used)" = "7200" ] &&
     tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'charged_sec=10 .*ended=daily-limit$'; echo $?)"
start_active RobloxPlayer
bash "$MON"
check "play at or over the cap is never charged again" \
  "$([ "$(get_state used)" = "7200" ] &&
     tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'charged_sec=0 .*ended=daily-limit$'; echo $?)"
stop_all

echo "=== Test 5c: a game relaunched mid-tick dies inside the enforcement window ==="
rm -f "$PLAYCAP_DIR/state"
write_config
printf 'date=%s\nused=99999\nbonus=0\nwarned=0\n' "$(date +%F)" > "$PLAYCAP_DIR/state"
( sleep 2; "$WORK/idle/RobloxPlayer" & echo $! > "$WORK/relaunched.pid" ) &
PLAYCAP_ENFORCE_SEC=8 bash "$MON"
kill -0 "$(cat "$WORK/relaunched.pid")" 2>/dev/null
check "relaunch during enforcement is killed" "$([ "$?" != "0" ]; echo $?)"
grep -q 'event=kill-failed' "$PLAYCAP_DIR/play.log"
check "no enforcement failure is logged when nothing survives" "$([ "$?" != "0" ]; echo $?)"
wait 2>/dev/null; stop_all

echo "=== Test 6: daily reset + history log ==="
write_config
printf 'date=2026-08-11\nused=5400\nbonus=600\nwarned=2\n' > "$PLAYCAP_DIR/state"
bash "$MON"
d=$(get_state date); u=$(get_state used); b=$(get_state bonus)
check "date updated to today (got: $d)" "$([ "$d" = "$(date +%F)" ]; echo $?)"
check "used reset (got: $u)" "$([ "$u" = "0" ]; echo $?)"
check "bonus reset (got: $b)" "$([ "$b" = "0" ]; echo $?)"
grep -q "2026-08-11 used_min=90" "$PLAYCAP_DIR/usage.log"
check "yesterday logged to usage.log" "$?"

echo "=== Test 7: disabling enforcement keeps console diagnostics ==="
start_active RobloxPlayer; RB_PID=$LAST_PID
sed -i '' 's/^enabled=.*/enabled=0/' "$PLAYCAP_DIR/config"
before=$(get_state used)
TEST_SESSION="$$|unknown|yes|no|Finder" bash "$MON"
after=$(get_state used)
kill -0 "$RB_PID" 2>/dev/null
alive=$?
check "no counting, no kill while OFF (used: $before->$after, alive=$alive)" \
  "$([ "$before" = "$after" ] && [ "$alive" = "0" ]; echo $?)"
tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'event=tick matched=none front_app=Finder .*charged_sec=0 rule=disabled ended=none$'
check "monitor logs the front app without a charge when enforcement is disabled" "$?"
stop_all

echo "=== Test 8: multiple targets ==="
rm -f "$PLAYCAP_DIR/state"
write_config
sed -i '' 's/^targets=.*/targets=roblox,minecraft/' "$PLAYCAP_DIR/config"
start_active MinecraftGame; MC_PID=$LAST_PID
bash "$MON"
used=$(get_state used)
check "minecraft pattern counts too (used=$used)" "$([ "$used" = "30" ]; echo $?)"
sed -i '' 's/^used=.*/used=7200/' "$PLAYCAP_DIR/state"
bash "$MON"
sleep 0.5
kill -0 "$MC_PID" 2>/dev/null
check "minecraft process killed over limit" "$([ "$?" != "0" ]; echo $?)"
tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q "event=tick matched=MinecraftGame:$MC_PID .*ended=daily-limit$"
check "other configured games are included in console diagnostics" "$?"
stop_all

echo "=== Test 9: PlayCap's own processes are excluded ==="
rm -f "$PLAYCAP_DIR/state"
write_config
sed -i '' 's/^targets=.*/targets=playcap/' "$PLAYCAP_DIR/config"
start_active PlayCapPanel; GUI_PID=$LAST_PID
bash "$MON"
used=$(get_state used)
kill -0 "$GUI_PID" 2>/dev/null
alive=$?
check "PlayCapPanel neither counted nor killed (used=$used, alive=$alive)" \
  "$([ "$used" = "0" ] && [ "$alive" = "0" ]; echo $?)"
stop_all

echo "=== Test 9b: idle tray-resident process is not counted but limits still apply ==="
rm -f "$PLAYCAP_DIR/state"
write_config
start_idle RobloxPlayer; TRAY_PID=$LAST_PID
bash "$MON"
used=$(get_state used)
kill -0 "$TRAY_PID" 2>/dev/null
alive=$?
check "idle process: not counted, stays alive (used=$used, alive=$alive)" \
  "$([ "$used" = "0" ] && [ "$alive" = "0" ]; echo $?)"
tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q "event=tick matched=RobloxPlayer:$TRAY_PID .*charged_sec=0 rule=cpu-fallback-idle ended=none$"
check "idle tray tick is logged without a charge" "$?"
# Reaching the limit blocks the process even when the tick isn't chargeable.
printf 'date=%s\nused=99999\nbonus=0\nwarned=0\n' "$(date +%F)" > "$PLAYCAP_DIR/state"
bash "$MON"
used=$(get_state used)
kill -0 "$TRAY_PID" 2>/dev/null
alive=$?
check "idle process over limit: killed without charge (used=$used, alive=$alive)" \
  "$([ "$used" = "99999" ] && [ "$alive" != "0" ] &&
     tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'charged_sec=0 rule=cpu-fallback-idle ended=daily-limit$'; echo $?)"
stop_all

echo "=== Test 10: ctl.sh commands ==="
write_config
bash "$CTL" status --raw | grep -q "^enabled=1"
check "status --raw returns enabled=1" "$?"
bash "$CTL" status --raw | grep -q "^targets=roblox"
check "status --raw returns targets" "$?"
bash "$CTL" set-weekday 90 >/dev/null
grep -q "^weekday_limit_min=90" "$PLAYCAP_DIR/config"
check "set-weekday 90 applied" "$?"
bash "$CTL" set-curfew 08:00 20:30 >/dev/null
grep -q "^allowed_end=20:30" "$PLAYCAP_DIR/config"
check "set-curfew applied" "$?"
bash "$CTL" set-targets roblox,minecraft >/dev/null
grep -q "^targets=roblox,minecraft" "$PLAYCAP_DIR/config"
check "set-targets applied" "$?"
bash "$CTL" set-targets 'bad;rm -rf' 2>/dev/null
check "set-targets rejects shell metacharacters" "$([ "$?" != "0" ]; echo $?)"
bash "$CTL" set-lang en >/dev/null
grep -q "^lang=en" "$PLAYCAP_DIR/config"
check "set-lang applied" "$?"
bash "$CTL" set-lang fr 2>/dev/null
check "set-lang rejects unsupported language" "$([ "$?" != "0" ]; echo $?)"
bash "$CTL" add-bonus 30 >/dev/null
b=$(get_state bonus)
check "add-bonus 30 -> bonus=1800 (got: $b)" "$([ "$b" = "1800" ]; echo $?)"
bash "$CTL" set-weekday abc 2>/dev/null
check "set-weekday rejects non-numeric" "$([ "$?" != "0" ]; echo $?)"

echo "=== Test 11: play log rotation ==="
write_config
dd if=/dev/zero of="$PLAYCAP_DIR/play.log" bs=1048576 count=2 2>/dev/null
start_idle RobloxPlayer
bash "$MON"
check "rotated log keeps one previous file and starts a private new log" \
  "$([ "$(stat -f %z "$PLAYCAP_DIR/play.log.1")" = "2097152" ] &&
     [ "$(stat -f %Lp "$PLAYCAP_DIR/play.log")" = "600" ] &&
     [ "$(wc -l < "$PLAYCAP_DIR/play.log" | tr -d ' ')" = "1" ]; echo $?)"
stop_all

echo "=== Test 12: foreground play with recent input, regardless of CPU ==="
rm -f "$PLAYCAP_DIR/state"
write_config
start_idle RobloxPlayer; RB_PID=$LAST_PID
TEST_LOCK=No
TEST_HID_IDLE_NS=120000000000
TEST_SESSION="$RB_PID|unknown|yes|no|Roblox"
bash "$MON"
check "input exactly 120 seconds old charges even with low CPU" "$([ "$(get_state used)" = "30" ]; echo $?)"
tail -n 1 "$PLAYCAP_DIR/play.log" | grep -Eq 'front_app=Roblox last_input=[0-9]{4}-.* charged_sec=30 rule=recent-input'
check "charged tick records front app and approximate last input time" "$?"
bash "$CTL" status --raw | grep -q '^running=1$'
check "status agrees with recent-input detection" "$?"
bash "$CTL" status --raw | grep -q '^input_idle_sec=120$'
check "config without an input idle setting defaults to 120 seconds" "$?"
bash "$CTL" set-input-idle 090 >/dev/null
grep -q '^input_idle_sec=90$' "$PLAYCAP_DIR/config"
check "set-input-idle stores a decimal seconds value" "$?"
bash "$CTL" set-input-idle -1 >/dev/null 2>&1
check "set-input-idle rejects invalid seconds" "$([ "$?" != "0" ]; echo $?)"
stop_all

echo "=== Test 13: each known failing gate skips even with high CPU ==="
start_active RobloxPlayer; RB_PID=$LAST_PID
expect_no_charge() {
  local before
  before=$(get_state used)
  bash "$MON"
  check "$1 (no charge; logs $2)" \
    "$([ "$(get_state used)" = "$before" ] &&
       tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q "charged_sec=0 rule=$2 ended=none$"; echo $?)"
}
expect_no_sample() {
  local before before_log
  before=$(get_state used)
  before_log=$(cksum < "$PLAYCAP_DIR/play.log")
  bash "$MON"
  check "$1 (no charge; no tick)" \
    "$([ "$(get_state used)" = "$before" ] &&
       [ "$(cksum < "$PLAYCAP_DIR/play.log")" = "$before_log" ]; echo $?)"
}
TEST_SESSION="$RB_PID|unknown|yes|no|Roblox"
expect_no_charge "120 seconds of idle input with a configured 90-second threshold" input-idle
TEST_HID_IDLE_NS=90000000001
expect_no_charge "one nanosecond over the configured threshold" input-idle
TEST_HID_IDLE_NS=1000000000
TEST_SESSION="$$|unknown|yes|no|YouTube Browser"
expect_no_charge "another app in front" not-frontmost
TEST_SESSION="$RB_PID|unknown|no|no|Roblox"
expect_no_charge "no visible game window" no-visible-window
TEST_SESSION="$RB_PID|unknown|yes|no|Roblox"
TEST_LOCK=Yes
expect_no_sample "IORegistry reports screen locked"
TEST_LOCK=No
TEST_SESSION="$RB_PID|yes|yes|no|Roblox"
expect_no_sample "window session reports screen locked"
TEST_SESSION="$RB_PID|unknown|yes|no|loginwindow"
expect_no_sample "loginwindow in front without a lock signal"
TEST_SESSION="$RB_PID|unknown|yes|yes|Roblox"
expect_no_sample "screensaver active"
TEST_SESSION=off-console expect_no_sample "window session is no longer on the console"
before=$(get_state used)
before_log=$(cksum < "$PLAYCAP_DIR/play.log")
TEST_CONSOLE_UID=$(( $(id -u) + 1 )) TEST_SESSION="$$|unknown|yes|no|Admin Browser" bash "$MON"
check "another user owns the console: no charge and no tick even with Roblox running" \
  "$([ "$(get_state used)" = "$before" ] && [ "$(cksum < "$PLAYCAP_DIR/play.log")" = "$before_log" ]; echo $?)"
TEST_SESSION="$$|unknown|unknown|unknown|YouTube Browser"
TEST_HID_IDLE_NS=""
expect_no_charge "known other app in front with missing input/window signals" not-frontmost
stop_all

echo "=== Test 14: a stalled console probe falls back to CPU ==="
printf '%s\n' '#!/bin/bash' \
  '[ "$8" = "-l" ] || exit 0' \
  'touch "$PLAYCAP_DIR/probe-ran"; printf "1|unknown|no|yes|Partial\n"; exec /bin/sleep 12' \
  > "$WORK/bin/launchctl"
chmod +x "$WORK/bin/launchctl"
write_config
printf 'date=%s\nused=7170\nbonus=0\nwarned=0\n' "$(date +%F)" > "$PLAYCAP_DIR/state"
start_active RobloxPlayer; RB_PID=$LAST_PID
SECONDS=0
(
  id() { if [ "$#" = 1 ] && [ "$1" = "-u" ]; then echo 0; else command id "$@"; fi; }
  export -f id
  bash "$MON"
)
elapsed=$SECONDS
check "hanging child-session diagnostic returns before the command's own sleep (elapsed: ${elapsed}s)" \
  "$([ -e "$PLAYCAP_DIR/probe-ran" ] && [ "$elapsed" -lt 8 ]; echo $?)"
check "timed-out session is unknown; CPU fallback charges the tick and enforces the limit" \
  "$(! kill -0 "$RB_PID" 2>/dev/null &&
     [ "$(get_state used)" = "7200" ] &&
     tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'front_app=unknown .*charged_sec=30 rule=cpu-fallback ended=daily-limit$'; echo $?)"
stop_all
rm -f "$WORK/bin/launchctl"

echo "=== Test 15: uninstall log retention ==="
UNINSTALL_DATA="$WORK/uninstall-data"
mkdir -p "$UNINSTALL_DATA"
mkdir -p "$WORK/uninstall-package/scripts"
cp "$REPO/scripts/uninstall.sh" "$WORK/uninstall-package/"
sed "s|^UPDATE_LOCK_DIR=.*|UPDATE_LOCK_DIR=\"$WORK/uninstall-lock\"|" "$REPO/scripts/update_lock.sh" \
  > "$WORK/uninstall-package/scripts/update_lock.sh"
touch "$UNINSTALL_DATA/play.log" "$UNINSTALL_DATA/play.log.1" "$UNINSTALL_DATA/usage.log" \
  "$UNINSTALL_DATA/remote.conf" "$UNINSTALL_DATA/remote.cursor" "$UNINSTALL_DATA/remote.policy"
run_uninstall() (
  id() { echo 0; }
  launchctl() { :; }
  rm() {
    local arg
    for arg; do
      case "$arg" in
        '/Library/Application Support/PlayCap'*) command rm -rf -- "$UNINSTALL_DATA${arg#'/Library/Application Support/PlayCap'}" ;;
      esac
    done
  }
  export -f id launchctl rm
  export UNINSTALL_DATA
  bash "$WORK/uninstall-package/uninstall.sh" "$@"
)
run_uninstall | grep -q 'Diagnostic logs removed; usage history kept'
check "default uninstall reports diagnostic log cleanup and usage history retention" "$?"
check "default uninstall removes both play logs and keeps usage history" \
  "$([ ! -e "$UNINSTALL_DATA/play.log" ] && [ ! -e "$UNINSTALL_DATA/play.log.1" ] &&
     [ -f "$UNINSTALL_DATA/usage.log" ]; echo $?)"
check "default uninstall removes remote credentials and state" \
  "$([ ! -e "$UNINSTALL_DATA/remote.conf" ] && [ ! -e "$UNINSTALL_DATA/remote.cursor" ] &&
     [ ! -e "$UNINSTALL_DATA/remote.policy" ]; echo $?)"
run_uninstall --purge >/dev/null
check "purge removes the entire support directory" "$([ ! -e "$UNINSTALL_DATA" ]; echo $?)"

echo "=== Test 16: a bonus added during a sample survives an idle tick ==="
write_config
printf 'date=%s\nused=60\nbonus=0\nwarned=1\n' "$(date +%F)" > "$PLAYCAP_DIR/state"
TEST_BONUS_CTL="$CTL" bash "$MON"
check "idle tick keeps a bonus added while the session was being sampled" \
  "$([ "$(get_state used)" = "60" ] && [ "$(get_state bonus)" = "1800" ]; echo $?)"

echo "=== Test 17: input idle range and uncharged curfew enforcement ==="
write_config
bash "$CTL" set-input-idle 30 >/dev/null &&
  grep -q '^input_idle_sec=30$' "$PLAYCAP_DIR/config"
check "set-input-idle accepts the minimum of 30 seconds" "$?"
for invalid in 0 29; do
  bash "$CTL" set-input-idle "$invalid" >/dev/null 2>&1
  check "set-input-idle rejects $invalid seconds" "$([ "$?" != 0 ]; echo $?)"
done
write_config input_idle_sec=0
rm -f "$PLAYCAP_DIR/state"
start_idle RobloxPlayer; RB_PID=$LAST_PID
TEST_SESSION="$RB_PID|unknown|yes|no|Roblox"
TEST_HID_IDLE_NS=60000000000
bash "$CTL" status --raw | grep -q '^input_idle_sec=120$'
check "status falls back to 120 seconds for an invalid config value" "$?"
bash "$MON"
check "monitor also falls back to 120 seconds (60-second-old input charges)" \
  "$([ "$(get_state used)" = "30" ]; echo $?)"
sed -i '' 's/^allowed_end=.*/allowed_end=00:00/' "$PLAYCAP_DIR/config"
TEST_HID_IDLE_NS=121000000000
bash "$MON"
check "curfew kills a game even when old input prevents charging" \
  "$(! kill -0 "$RB_PID" 2>/dev/null && [ "$(get_state used)" = "30" ] &&
     tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'charged_sec=0 rule=input-idle ended=curfew$'; echo $?)"
stop_all

echo "=== Test 18: curfew warnings for a background game ==="
write_config
sed -i '' 's/^allowed_end=.*/allowed_end=21:00/' "$PLAYCAP_DIR/config"
printf 'date=%s\nused=7170\nbonus=0\nwarned=0\n' "$(date +%F)" > "$PLAYCAP_DIR/state"
start_idle RobloxPlayer; RB_PID=$LAST_PID
TEST_SESSION="$$|unknown|yes|no|Browser"
TEST_HID_IDLE_NS=1000000000
background_tick() (
  local hour="$1" minute="$2"
  date() {
    case "$1" in
      +%H) echo "$TEST_HOUR" ;;
      +%M) echo "$TEST_MINUTE" ;;
      *) command date "$@" ;;
    esac
  }
  export -f date
  TEST_HOUR="$hour" TEST_MINUTE="$minute" bash "$MON"
)
background_tick 20 45
check "background game gets no countdown for 30 seconds of unspent daily time" \
  "$([ "$(get_state warned)" = "0" ]; echo $?)"
for band in 50:1 55:2 59:3; do
  background_tick 20 "${band%:*}"
  check "background game reaches curfew warning stage ${band#*:} at 20:${band%:*} without charging" \
    "$([ "$(get_state warned)" = "${band#*:}" ] && [ "$(get_state used)" = "7170" ] &&
       kill -0 "$RB_PID" 2>/dev/null; echo $?)"
done
stop_all

echo "=== Test 19: remote sync ==="
rm -f "$PLAYCAP_DIR/play.log" "$PLAYCAP_DIR/play.log.1"
export MOCK_CURL="$WORK/remote"
mkdir "$MOCK_CURL"
printf '%s\n' '#!/bin/bash' 'body=$(cat)' 'case "${!#}" in' \
  '*/device_fetch_commands) cat "$MOCK_CURL/commands" ;;' \
  '*/device_push_ticks) [ ! -f "$MOCK_CURL/offline" ] || exit 7; printf "%s\n" "$body" >> "$MOCK_CURL/pushes" ;;' \
  '*/device_ack_command) printf "%s\n" "$body" >> "$MOCK_CURL/acks"; [ ! -f "$MOCK_CURL/noack" ] ;;' \
  '*/device_fetch_default_limits) [ ! -f "$MOCK_CURL/default-limits" ] || cat "$MOCK_CURL/default-limits" ;;' \
  '*/device_ack_default_limits) printf "%s\n" "$body" >> "$MOCK_CURL/limits-acks" ;;' \
  '*/device_report_settings) printf "%s\n" "$body" >> "$MOCK_CURL/settings" ;;' \
  '*/device_report_update_status) printf "%s\n" "$body" >> "$MOCK_CURL/update-status" ;;' \
  '*) exit 1 ;; esac' > "$WORK/bin/curl"
chmod +x "$WORK/bin/curl"
sync_remote() { /usr/bin/perl "$REPO/scripts/remote_sync.pl"; }
set_command() {
  printf '[{"id":"00000000-0000-0000-0000-0000000000%s","local_day":"%s","action":"%s","minutes":%s}]\n' \
    "$1" "$2" "$3" "$4" > "$MOCK_CURL/commands"
}
printf 'url=https://test.supabase.co\nanon_key=public\ndevice_secret=%064d\n' 0 > "$PLAYCAP_DIR/remote.conf"
set_command 01 "$(date +%F)" bonus_minutes 30
chmod 644 "$PLAYCAP_DIR/remote.conf"
sync_remote
check "config with unsafe permissions is ignored" "$([ ! -e "$PLAYCAP_DIR/remote.policy" ]; echo $?)"
chmod 600 "$PLAYCAP_DIR/remote.conf"
touch "$MOCK_CURL/noack"
sync_remote
sync_remote
check "lost acknowledgement does not apply bonus twice" \
  "$(grep -qx 'bonus=1800' "$PLAYCAP_DIR/remote.policy" && [ "$(wc -l < "$MOCK_CURL/acks" | tr -d ' ')" = 2 ]; echo $?)"
rm "$MOCK_CURL/noack"
for item in '02 disable_limit_today 0' '03 unknown 0' '04 bonus_minutes 999'; do
  read -r command_id action minutes <<< "$item"
  set_command "$command_id" "$(date +%F)" "$action" "$minutes"
  sync_remote
done
check "invalid actions and amounts are acknowledged without changing the cap" \
  "$(grep -qx 'limit_off=1' "$PLAYCAP_DIR/remote.policy" &&
     grep -qx 'bonus=1800' "$PLAYCAP_DIR/remote.policy" &&
     [ "$(grep -c '"outcome":"invalid"' "$MOCK_CURL/acks")" = 2 ]; echo $?)"
set_command 05 2020-01-01 restore_limit 0
sync_remote
check "past-day action expires without removing today's override" \
  "$(grep -qx 'limit_off=1' "$PLAYCAP_DIR/remote.policy" && tail -n 1 "$MOCK_CURL/acks" | grep -q '"outcome":"expired"'; echo $?)"

write_config
TEST_CONSOLE_UID=$(( $(id -u) + 1 )) TEST_SESSION="$$|unknown|yes|no|Admin Browser" background_tick 20 00
sync_remote
check "paired Mac with a different console user creates or uploads no sample" \
  "$([ ! -e "$PLAYCAP_DIR/play.log" ] && [ ! -e "$MOCK_CURL/pushes" ]; echo $?)"
TEST_LOCK=Yes TEST_SESSION="$$|unknown|yes|no|Finder" background_tick 20 00
TEST_SESSION="$$|unknown|yes|no|loginwindow" background_tick 20 00
TEST_SESSION="$$|unknown|yes|yes|ScreenSaverEngine" background_tick 20 00
sync_remote
check "paired Mac without a running game creates or uploads no lock, loginwindow or screensaver samples" \
  "$([ ! -e "$PLAYCAP_DIR/play.log" ] && [ ! -e "$MOCK_CURL/pushes" ]; echo $?)"
TEST_SESSION="$$|unknown|yes|no|Finder" background_tick 20 00
printf 'date=%s\nused=99999\nbonus=60\nwarned=0\n' "$(date +%F)" > "$PLAYCAP_DIR/state"
start_idle RobloxPlayer; RB_PID=$LAST_PID
TEST_SESSION="$RB_PID|unknown|yes|no|Roblox Player"
TEST_HID_IDLE_NS=1000000000
background_tick 20 00
check "same-day override still charges play and prevents daily-limit termination" \
  "$(kill -0 "$RB_PID" && [ "$(get_state used)" = 100029 ] &&
     tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'status=limit-off idle_sec=1 .*ended=none$'; echo $?)"
background_tick 23 59
check "curfew still terminates during a daily cap override" \
  "$(! kill -0 "$RB_PID" && tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'status=curfew .*ended=curfew$'; echo $?)" 2>/dev/null
stop_all

touch "$MOCK_CURL/offline"
sync_remote
check "offline upload does not advance cursor" "$([ ! -e "$PLAYCAP_DIR/remote.cursor" ]; echo $?)"
rm "$MOCK_CURL/offline"
sync_remote
sync_remote
check "successful upload includes the front app without a game, skips end events, and does not replay" \
  "$(/usr/bin/perl -MJSON::PP -ne '
    my $rows = decode_json($_)->{rows}; die unless @$rows == 3 && $. == 1;
    die unless $rows->[0]{front_app} eq "Finder" && $rows->[0]{rule} eq "not-running" &&
      $rows->[0]{charged_sec} == 0;
    die unless $rows->[1]{front_app} eq "Roblox Player" && $rows->[1]{used_sec} == 100029 &&
      $rows->[1]{idle_sec} == 1 && $rows->[2]{ended} eq "curfew";
  ' "$MOCK_CURL/pushes" && [ "$(wc -l < "$MOCK_CURL/pushes" | tr -d ' ')" = 1 ]; echo $?)"
start_idle RobloxPlayer
background_tick 20 00
mv "$PLAYCAP_DIR/play.log" "$PLAYCAP_DIR/play.log.1"
background_tick 20 01
sync_remote
check "unread rotated and new rows both upload without replaying old rows" \
  "$([ "$(wc -l < "$MOCK_CURL/pushes" | tr -d ' ')" = 3 ] &&
     tail -n 2 "$MOCK_CURL/pushes" | /usr/bin/perl -MJSON::PP -ne 'die unless @{decode_json($_)->{rows}} == 1'; echo $?)"
set_command 06 "$(date +%F)" restore_limit 0
sync_remote
check "restore clears only the override, not today's bonus" \
  "$(grep -qx 'limit_off=0' "$PLAYCAP_DIR/remote.policy" &&
     grep -qx 'bonus=1800' "$PLAYCAP_DIR/remote.policy"; echo $?)"

printf '[]\n' > "$MOCK_CURL/commands"
sed -i '' 's/^used=.*/used=0/' "$PLAYCAP_DIR/state"
touch "$MOCK_CURL/offline"
TEST_SESSION="$$|unknown|yes|no|Old pairing" background_tick 20 02
sync_remote
mv "$PLAYCAP_DIR/play.log" "$PLAYCAP_DIR/play.log.1"
TEST_SESSION="$$|unknown|yes|no|Old pairing after rotation" background_tick 20 03
sed -i '' "s/^device_secret=.*/device_secret=$(printf '%064d' 1)/" "$PLAYCAP_DIR/remote.conf"
TEST_SESSION="$$|unknown|yes|no|New pairing" background_tick 20 04
rm "$MOCK_CURL/offline"
: > "$MOCK_CURL/pushes"
sync_remote
check "re-pairing uploads only samples collected for the new pairing" \
  "$(/usr/bin/perl -MJSON::PP -ne '
    my $body = decode_json($_);
    exit 1 unless $. == 1 && $body->{device_secret} eq sprintf("%064d",1)
      && @{$body->{rows}} == 1 && $body->{rows}[0]{front_app} eq "New pairing";
  ' "$MOCK_CURL/pushes" && [ -s "$MOCK_CURL/pushes" ]; echo $?)"

last_tick=$(tail -n 1 "$PLAYCAP_DIR/play.log")
printf '%s\n' "$last_tick" "$last_tick" | sed \
  -e '1s/matched=RobloxPlayer:[0-9]*/&\\,OtherGame:456/' \
  -e '2s/matched=RobloxPlayer:[0-9]*/&,OtherGame:456/' >> "$PLAYCAP_DIR/play.log"
: > "$MOCK_CURL/pushes"
sync_remote
check "queued Roblox ticks upload with escaped and bare process separators" \
  "$([ -s "$MOCK_CURL/pushes" ] && /usr/bin/perl -MJSON::PP -ne '
    die unless $. == 1 && @{decode_json($_)->{rows}} == 2;
  ' "$MOCK_CURL/pushes"; echo $?)"
stop_all

echo "=== Test 20: remote reset today ==="
set_command 07 "$(date +%F)" disable_limit_today 0
sync_remote
printf 'date=%s\nused=900\nbonus=60\nwarned=2\n' "$(date +%F)" > "$PLAYCAP_DIR/state"
set_command 08 "$(date +%F)" reset_today 0
: > "$MOCK_CURL/acks"
sync_remote
check "reset remains pending until the monitor writes it" \
  "$([ "$(get_state used)" = 900 ] && [ ! -s "$MOCK_CURL/acks" ]; echo $?)"
start_idle RobloxPlayer; RB_PID=$LAST_PID
TEST_SESSION="$RB_PID|unknown|yes|no|Roblox Player"
background_tick 20 00
check "reset tick is zero even during play and preserves bonuses and pause" \
  "$([ "$(get_state used)" = 0 ] && [ "$(get_state bonus)" = 60 ] &&
     grep -qx 'bonus=1800' "$PLAYCAP_DIR/remote.policy" &&
     tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'used_sec=0 .*limit_off=1 .*charged_sec=0 rule=reset-today ended=none$'; echo $?)"
: > "$MOCK_CURL/pushes"
touch "$MOCK_CURL/noack"
sync_remote
check "reset request is acknowledged and reported with its timeline reason" \
  "$(grep -q '"outcome":"applied"' "$MOCK_CURL/acks" &&
     grep -q '"rule":"reset-today"' "$MOCK_CURL/pushes" &&
     grep -q 'event=reset-today source=remote previous_used_sec=900' "$PLAYCAP_DIR/play.log"; echo $?)"
background_tick 20 01
rm "$MOCK_CURL/noack"
sync_remote
check "lost reset acknowledgement does not clear play counted after reset" \
  "$([ "$(get_state used)" = 30 ]; echo $?)"
set_command 09 2020-01-01 reset_today 0
sync_remote
background_tick 20 02
check "past-day reset expires without resetting the current day" \
  "$([ "$(get_state used)" = 60 ] && tail -n 1 "$MOCK_CURL/acks" | grep -q '"outcome":"expired"'; echo $?)"
set_command 10 "$(date +%F)" reset_today 0
sync_remote
background_tick 23 59
check "reset does not bypass curfew" \
  "$(! kill -0 "$RB_PID" && tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'rule=reset-today ended=curfew$'; echo $?)" 2>/dev/null
stop_all

write_config
sed -i '' 's/^enabled=1$/enabled=0/' "$PLAYCAP_DIR/config"
printf 'date=2020-01-01\nused=420\nbonus=0\nwarned=0\n' > "$PLAYCAP_DIR/state"
set_command 11 "$(date +%F)" reset_today 0
sync_remote
background_tick 20 00
background_tick 20 01
check "a reset while monitoring is disabled archives prior-day usage exactly once" \
  "$([ "$(get_state date)" = "$(date +%F)" ] && [ "$(get_state used)" = 0 ] &&
     [ "$(grep -Fxc '2020-01-01 used_min=7' "$PLAYCAP_DIR/usage.log")" = 1 ]; echo $?)"

write_config
printf 'date=2020-01-01\nused=420\nbonus=0\nwarned=0\n' > "$PLAYCAP_DIR/state"
mv "$PLAYCAP_DIR/usage.log" "$WORK/history"
mkdir "$PLAYCAP_DIR/usage.log"
set_command 12 "$(date +%F)" reset_today 0
sync_remote
start_idle RobloxPlayer; RB_PID=$LAST_PID
background_tick 23 59 2>"$WORK/history-error"
check "rollover history failure is logged without skipping curfew" \
  "$(! kill -0 "$RB_PID" && [ "$(get_state date)" = "$(date +%F)" ] &&
     grep -q 'could not archive usage for 2020-01-01' "$WORK/history-error" &&
     tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q 'rule=reset-today ended=curfew$'; echo $?)" 2>/dev/null
stop_all
rmdir "$PLAYCAP_DIR/usage.log"
mv "$WORK/history" "$PLAYCAP_DIR/usage.log"

printf 'date=%s\nused=900\nbonus=0\nwarned=2\n' "$(date +%F)" > "$PLAYCAP_DIR/state"
set_command 13 "$(date +%F)" reset_today 0
sync_remote
: > "$MOCK_CURL/pushes"
TEST_LOCK=Yes background_tick 20 00
TEST_LOCK=Yes background_tick 20 01
sync_remote
check "a remote reset while locked uploads only the zero-usage reset tick" \
  "$([ "$(get_state used)" = 0 ] && /usr/bin/perl -MJSON::PP -ne '
    my $rows = decode_json($_)->{rows};
    die unless @$rows == 1 && $rows->[0]{rule} eq "reset-today" &&
      $rows->[0]{used_sec} == 0 && $rows->[0]{charged_sec} == 0;
    END { die unless $. == 1 }
  ' "$MOCK_CURL/pushes"; echo $?)"

echo "=== Device version reporting ==="
mkdir "$WORK/libexec"
cp "$REPO/scripts/remote_sync.pl" "$WORK/libexec/remote_sync.pl"
printf '42\n' > "$WORK/libexec/VERSION"
printf '[]\n' > "$MOCK_CURL/commands"
rm -f "$PLAYCAP_DIR/play.log" "$PLAYCAP_DIR/play.log.1"
/usr/bin/perl "$WORK/libexec/remote_sync.pl"
printf '1800000000\n' > "$PLAYCAP_DIR/.update-checked"
/usr/bin/perl "$WORK/libexec/remote_sync.pl"
check "version and last successful check report without any activity samples" \
  "$(/usr/bin/perl -MJSON::PP -ne '
    my $row = decode_json($_);
    die unless $row->{installed_version} == 42 &&
      ($. == 1 ? !defined $row->{last_update_check_epoch} : $row->{last_update_check_epoch} == 1800000000);
    END { die unless $. == 2 }
  ' "$MOCK_CURL/update-status"; echo $?)"
rm "$PLAYCAP_DIR/.update-checked"

printf '%s\n' enabled=0 weekday_limit_min=45 weekend_limit_min=90 allowed_start=08:00 \
  allowed_end=20:30 targets=roblox,Chess target_user=player input_idle_sec=75 \
  ignored_config=not-uploaded > "$PLAYCAP_DIR/config"
chmod 644 "$PLAYCAP_DIR/config"
: > "$MOCK_CURL/settings"
sync_remote
check "settings report without activity and include only allowlisted fields" \
  "$(/usr/bin/perl -MJSON::PP -ne '
    my $r = decode_json($_);
    die unless keys(%$r) == 9 && exists $r->{enabled} && !$r->{enabled} &&
      $r->{weekday_limit_min} == 45 && $r->{weekend_limit_min} == 90 &&
      $r->{allowed_start} eq "08:00" && $r->{allowed_end} eq "20:30" &&
      $r->{targets} eq "roblox,Chess" && $r->{target_user} eq "player" && $r->{input_idle_sec} == 75;
    END { die unless $. == 1 }
  ' "$MOCK_CURL/settings"; echo $?)"

echo "=== Remote default limits ==="
printf '%s\n' '{"id":"00000000-0000-0000-0000-000000000101","weekday_limit_min":0,"weekend_limit_min":1441}' \
  > "$MOCK_CURL/default-limits"
sync_remote
check "invalid remote limits do not change the config or acknowledge the request" \
  "$(grep -qx 'weekday_limit_min=45' "$PLAYCAP_DIR/config" &&
     grep -qx 'weekend_limit_min=90' "$PLAYCAP_DIR/config" &&
     [ ! -e "$MOCK_CURL/limits-acks" ]; echo $?)"
printf '%s\n' '{"id":"00000000-0000-0000-0000-000000000102","weekday_limit_min":0,"weekend_limit_min":105}' \
  > "$MOCK_CURL/default-limits"
sync_remote
check "saved defaults update the Mac config and leave other settings untouched" \
  "$(grep -qx 'weekday_limit_min=0' "$PLAYCAP_DIR/config" &&
     grep -qx 'weekend_limit_min=105' "$PLAYCAP_DIR/config" &&
     grep -qx 'ignored_config=not-uploaded' "$PLAYCAP_DIR/config" &&
     grep -qx 'allowed_start=08:00' "$PLAYCAP_DIR/config"; echo $?)"
check "updated defaults are reported and the exact request is acknowledged" \
  "$(tail -n 1 "$MOCK_CURL/settings" | /usr/bin/perl -MJSON::PP -ne '
    my $r = decode_json($_);
    die unless $r->{weekday_limit_min} == 0 && $r->{weekend_limit_min} == 105;
  ' && grep -q '"request_id":"00000000-0000-0000-0000-000000000102"' "$MOCK_CURL/limits-acks"; echo $?)"
rm "$MOCK_CURL/default-limits"

write_config
rm -f "$PLAYCAP_DIR/state" "$PLAYCAP_DIR/remote.policy"
for fixture in 'weekday 5 060 60' 'weekend 6 08 8' 'weekend 7 09 9'; do
  read -r period test_dow entered expected <<< "$fixture"
  check "$period limit $entered is interpreted as $expected decimal minutes" \
    "$(date() {
        case "${!#}" in
          +%u) printf '%s\n' "$TEST_DOW" ;;
          +%H) echo 20 ;;
          +%M) echo 00 ;;
          *) command date "$@" ;;
        esac
      }
      export -f date
      export TEST_DOW="$test_dow"
      bash "$CTL" "set-$period" "$entered" >/dev/null &&
        bash "$MON" &&
        tail -n 1 "$PLAYCAP_DIR/play.log" | grep -q "limit_sec=$(( expected * 60 )) " &&
        bash "$CTL" status --raw | grep -qx "limit_today_min=$expected"
      echo $?)"
done

echo "=== Test 21: unattended installer updates ==="
# shellcheck source=tests/updater_cases.sh
. "$REPO/tests/updater_cases.sh"

echo ""
echo "==== RESULT: PASS=$pass FAIL=$fail ===="
[ "$fail" = "0" ]
