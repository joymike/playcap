#!/bin/bash

UPDATE_LOCK_DIR=/var/run/com.nabehiro.playcap.update

lock_updates() {
  local wait_seconds="$1" result
  (umask 077; mkdir "$UPDATE_LOCK_DIR") 2>/dev/null || true
  if [ -L "$UPDATE_LOCK_DIR" ] || [ ! -d "$UPDATE_LOCK_DIR" ] ||
     [ "$(stat -f '%u:%Lp' "$UPDATE_LOCK_DIR")" != "$EUID:700" ]; then
    echo "Unsafe PlayCap lock directory: $UPDATE_LOCK_DIR" >&2
    return 1
  fi
  (umask 077; : >> "$UPDATE_LOCK_DIR/lock") &&
    exec 9<>"$UPDATE_LOCK_DIR/lock" || return 1
  # The shell keeps fd 9 open, so the kernel releases the lock when it closes.
  /usr/bin/perl -MFcntl=:flock -MErrno=EWOULDBLOCK -e '
    open my $lock, "<&=9" or die "Open PlayCap lock: $!";
    my $remaining = shift;
    until (flock($lock, LOCK_EX | LOCK_NB)) {
      die "Acquire PlayCap lock: $!" unless $! == EWOULDBLOCK;
      exit 75 if $remaining-- == 0;
      sleep 1;
    }
  ' "$wait_seconds" && return 0
  result=$?
  exec 9>&-
  return "$result"
}
