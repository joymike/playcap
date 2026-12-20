# Shared process matching and activity sampling for monitor.sh and ctl.sh.

probe_timeout() {
  # Only the supervisor writes to the tick's stdout, even if a descendant
  # escapes the process group and keeps the probe's private pipe open.
  /usr/bin/perl -e '
    use POSIX qw(setpgid _exit);
    pipe(my $in, my $out) or exit 1;
    my $pid = fork();
    defined($pid) or exit 1;
    if (!$pid) {
      defined(setpgid(0, 0)) or _exit(1);
      close $in;
      open(STDOUT, ">&", $out) or _exit(1);
      close $out;
      exec @ARGV or _exit(1);
    }
    close $out;
    setpgid($pid, $pid);
    sub abort_probe {
      kill "KILL", -$pid, $pid;
      _exit(1);
    }
    $SIG{ALRM} = \&abort_probe;
    alarm 3;
    my $result = "";
    while (1) {
      my $size = sysread($in, my $chunk, 4096);
      abort_probe() unless defined($size);
      last unless $size;
      $result .= $chunk;
      abort_probe() if length($result) > 16384;
    }
    waitpid($pid, 0) == $pid && $? == 0 or exit 1;
    alarm 0;
    print $result;
  ' -- "$@" </dev/null
}

collect_pids() {
  local target_uid="$1" patterns="$2" pat pid name
  local -a items
  IFS=, read -r -a items <<< "$patterns"
  for pat in "${items[@]}"; do
    [ -n "$pat" ] || continue
    # Match by process name, not arguments; never match PlayCap itself.
    for pid in $(pgrep -U "$target_uid" -i "$pat" 2>/dev/null); do
      name=$(basename "$(ps -o comm= -p "$pid" 2>/dev/null)" 2>/dev/null)
      case "$name" in ''|PlayCap*|playcap*) continue ;; esac
      printf '%s\n' "$pid"
    done
  done | sort -u
}

parse_idle_limit() {
  local seconds
  case "$1" in
    ''|*[!0-9]*|??????????*) return 1 ;;
  esac
  seconds=$(( 10#$1 ))
  [ "$seconds" -ge 30 ] || return 1
  echo "$seconds"
}

sample_session() {
  local target_uid="$1"
  local js='
    ObjC.import("AppKit");
    ObjC.import("CoreGraphics");

    function run(argv) {
      const session = ObjC.deepUnwrap(ObjC.castRefToObject($.CGSessionCopyCurrentDictionary()));
      if (!session) return "";
      if (session.kCGSSessionUserIDKey !== Number(argv[0]) ||
          session.kCGSSessionOnConsoleKey !== true || session.kCGSessionLoginDoneKey !== true) {
        return "off-console";
      }

      const app = $.NSWorkspace.sharedWorkspace.frontmostApplication;
      const pid = Number(app.processIdentifier) || 0;
      const name = (ObjC.unwrap(app.localizedName) || "").replace(/[\r\n]/g, " ");
      const bundle = ObjC.unwrap(app.bundleIdentifier) || "";
      const locked = session.CGSSessionScreenIsLocked === true ? "yes" :
        session.CGSSessionScreenIsLocked === false ? "no" : "unknown";
      if (bundle === "com.apple.loginwindow" || /^loginwindow$/i.test(name)) {
        return [pid, locked, "unknown", "unknown", "loginwindow"].join("|");
      }
      const saverPattern = /^(ScreenSaverEngine|legacyScreenSaver|WallpaperScreenSaver)$/i;
      let saver = "unknown";
      let visible = "unknown";
      const windows = ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo(1, 0)));
      if (Array.isArray(windows) && windows.length > 0) {
        saver = windows.some(w => saverPattern.test(w.kCGWindowOwnerName)) ? "yes" : "no";
        if (pid) {
          visible = windows.some(w => w.kCGWindowOwnerPID === pid && w.kCGWindowLayer === 0 &&
            w.kCGWindowIsOnscreen && w.kCGWindowAlpha > 0 &&
            w.kCGWindowBounds.Width > 0 && w.kCGWindowBounds.Height > 0) ? "yes" : "no";
        }
      }
      if (saverPattern.test(name) || bundle === "com.apple.ScreenSaver.Engine") saver = "yes";
      return [pid, locked, visible, saver, name].join("|");
    }'
  case "$(id -u)" in
    "$target_uid") probe_timeout osascript -l JavaScript -e "$js" "$target_uid" ;;
    0) probe_timeout launchctl asuser "$target_uid" sudo -n -u "#$target_uid" \
         /usr/bin/osascript -l JavaScript -e "$js" "$target_uid" ;;
    *) return 1 ;;
  esac
}

sample_activity() {
  local target_uid="$1" pidlist="$2" idle_limit="$3" cpu_threshold="$4"
  local console_uid snapshot front_pid session_locked visible saver lock_state
  console_user_active=0
  idle_sec=""
  console_uid=$(stat -f %u /dev/console 2>/dev/null) || console_uid=""
  if [ "$console_uid" != "$target_uid" ] || [ "$console_uid" = 0 ]; then
    rule=not-console-user
    return 1
  fi

  lock_state=$(ioreg -n Root -d 1 2>/dev/null \
    | awk '/"IOConsoleLocked" = (Yes|No)$/ {print $NF; exit}')
  if [ "$lock_state" = Yes ]; then
    rule=screen-locked
    return 1
  fi

  snapshot=$(sample_session "$target_uid" 2>/dev/null) || snapshot=""
  if [ "$snapshot" = off-console ]; then
    rule=not-console-user
    return 1
  fi
  IFS='|' read -r front_pid session_locked visible saver front_app <<< "$snapshot"
  if [ "$session_locked" = yes ] || [ "$front_app" = loginwindow ]; then
    rule=screen-locked
    return 1
  fi
  if [ "$saver" = yes ] || pgrep -U "$target_uid" -ix ScreenSaverEngine >/dev/null 2>&1; then
    rule=screensaver
    return 1
  fi

  console_user_active=1
  idle_sec=$(ioreg -r -k HIDIdleTime -d 1 2>/dev/null | awk '
    /"HIDIdleTime" = [0-9]+/ {
      sec = $NF / 1000000000; printf "%.0f\n", int(sec) + (sec > int(sec)); exit
    }')
  if [ -z "$pidlist" ]; then
    rule=not-running
  elif [[ "$front_pid" =~ ^[1-9][0-9]*$ && ",$pidlist," != *",$front_pid,"* ]]; then
    rule=not-frontmost
  elif [ "$visible" = no ]; then
    rule=no-visible-window
  elif [ -n "$idle_sec" ] && [ "$idle_sec" -gt "$idle_limit" ]; then
    rule=input-idle
  elif [[ "$front_pid" =~ ^[1-9][0-9]*$ ]] &&
    [ "$visible" = yes ] && { [ "$lock_state" = No ] || [ "$session_locked" = no ]; } &&
    [ "$saver" = no ] && [ -n "$idle_sec" ]; then
    rule=recent-input
    return 0
  elif ps -o %cpu= -p "$pidlist" 2>/dev/null \
    | awk -v t="$cpu_threshold" '{s+=$1} END {exit !(NR && s>=t)}'; then
    rule=cpu-fallback
    return 0
  else
    rule=cpu-fallback-idle
  fi
  return 1
}
