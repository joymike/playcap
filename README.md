# PlayCap

**Daily game time limits for Roblox on Mac — enforced at the device level, so they actually work.**

日本語版: [README.ja.md](README.ja.md) / セットアップ: [INSTALL.ja.md](INSTALL.ja.md)

<img src="docs/screenshots/gui-en.png" alt="PlayCap parent control panel" width="440">

macOS Screen Time famously fails to limit Roblox (it is not a Mac App Store app — see the
Apple Community threads with hundreds of "me too"s). Roblox's own parental controls only
cover the single account a parent has linked — and per Roblox's own help center, at age 13
the child takes over the screen-time setting themselves ("At age 13, children directly manage
these settings: Screen time limits"); parents keep visibility, not control. Any new, unlinked
account (sign-up needs nothing more than a birthday) falls outside the limits entirely.

PlayCap takes a different approach: a tiny root-level monitor on the Mac itself counts play
time and quits the game when time is up — **no matter which Roblox account is logged in**.

## Features

- Daily play time limit (separate weekday / weekend settings)
- Play counts only when the game is frontmost in the monitored user's console
  session, has a visible on-screen window, the screen is unlocked with no
  screensaver, and there was recent input. An idle tray process or a game left
  beside a foreground browser does not count.
- Allowed-hours window (e.g. nothing before 07:00 or after 21:00)
- Warnings at 10 / 5 / 1 minutes remaining, then the game quits
- "+30 min today" bonus button (auto-resets tomorrow)
- Last-7-days usage history
- Local, administrator-only activity log: one diagnostic entry per 30-second tick while the monitored account is the active Mac user
- Works for any app by process name (`roblox` by default; add `minecraft` etc.)
- English / Japanese UI and notifications (auto-detected)
- **Parent-only settings**: every change requires the macOS administrator password.
  The child uses a Standard account and cannot stop the monitor, edit settings, or
  change the clock
- No telemetry or accounts required. Activity stays on the Mac unless you enable
  remote reporting.

## How it works

```
[root LaunchDaemon] every 30s
      │
      ▼
[monitor.sh] ── pgrep by process name (never -f: no false matches on browser URLs)
      │           ├─ counts foreground, visible play with recent input
      │           │   (CPU fallback only when a required signal is unavailable)
      │           ├─ notifies the child's session at 10/5/1 min remaining
      │           └─ over the limit / outside allowed hours → kills the game
      ▼
[/Library/Application Support/PlayCap/]
      ├─ config     (key=value, root-owned, world-readable)
      ├─ state      (today's seconds / bonus / warning stage)
      ├─ usage.log  (daily history)
      └─ play.log   (per-tick diagnostics; one rotated copy, play.log.1)

[playcap] settings CLI (symlinked to /usr/local/bin). Read for everyone, write = root only
[PlayCap.app] parent GUI. Changes go through the macOS admin-auth dialog
```

To see why time was used, run `sudo tail -n 40 "/Library/Application Support/PlayCap/play.log"`.
Each tick shows the time, matched process names/PIDs, sampled front app, approximate
last input time (not what was typed or clicked), charged seconds and counting rule.
`ended` distinguishes the daily limit from curfew, which also gets a separate event.
The logs rotate at 2 MiB, keeping one previous file. They stay on the Mac unless
you opt in to remote reporting.

The recent-input window is 120 seconds by default, with a minimum of 30 seconds. Change it with
`sudo playcap set-input-idle 90` (the `input_idle_sec` setting).

## Remote dashboard (optional)

From a phone or another computer, check how much play was counted and why,
see daily history, or give 15, 30 or 60 extra minutes. You can also pause the
daily cap for the rest of the Mac’s day and restore it early, or reset today’s
used time to zero. Curfew still applies.
The feature is off by default and uses your own Supabase project when enabled.
[Set up the parent dashboard](remote/README.md).

## Install

See [INSTALL.en.md](INSTALL.en.md). Short version: extract the zip on the child's Mac,
double-click `Install.command`, enter the admin password, pick the child's account.

Requirements: Apple Silicon Mac, macOS 14+, child account set to Standard (non-admin).

### Automatic updates

Install an updater-enabled package from [GitHub Releases](https://github.com/joymike/playcap/releases/latest)
once on the Mac. Older installations do not update themselves until you run this
installer. Future updates run without an administrator prompt, SSH access, or
being on the same network. The updater checks at installation and about every
four hours when online. If the Mac was asleep when a check was scheduled,
macOS runs the missed check on wake. If it is offline, PlayCap continues to
enforce limits and the updater retries at a later check.

The system updater downloads only newer versions from the GitHub repository
pinned at installation (`joymike/playcap`), over HTTPS. It checks the installer
ZIP against the release's SHA-256 checksum before replacing files. This check
trusts releases published by that repository; it is not an independent signature.
Your settings, logs, usage history, and remote pairing are kept. The updater
restarts the monitor and remote sync and rolls back the installed files if they
cannot be loaded or the PlayCap status check fails.

To opt out, use an administrator account to edit
`/Library/Application Support/PlayCap/update.conf` and change `enabled=1`
to `enabled=0`. Leave its repository setting and permissions unchanged.
Update results are logged to `/Library/Application Support/PlayCap/update.log`.

## Build from source

Everything is open source (MIT). With Command Line Tools installed:

```bash
./gui/build.sh      # builds gui/dist/PlayCap.app (no Xcode needed)
./package.sh        # builds dist/PlayCap-installer.zip
bash tests/test_core.sh   # runs the core tests (no root required)
node --test tests/test_dashboard.cjs  # runs the dashboard tests (Node.js 18+)
```

Prefer not to build it yourself? **[Get the ready-made package ($9.99)](https://nabe16.gumroad.com/l/playcap)** —
prebuilt, tested, with an illustrated setup guide (English/Japanese) and email support.

## Honest limitations

- PlayCap samples every 30 seconds. It checks the front app **at the tick**, not
  which app received the last input. Switching back to a game just after using
  another app can still count that tick. A `cpu-fallback` log entry means the
  monitor couldn't determine all required signals and used CPU activity instead.
- A technically savvy child could copy and rename the game binary to dodge process-name
  matching. Check usage.log if reported play time looks implausibly low
- Notifications are best-effort (macOS may ask for notification permission once);
  enforcement (quitting the game) does not depend on them
- Not affiliated with, endorsed by, or sponsored by Roblox Corporation.
  "Roblox" is a trademark of Roblox Corporation, used here only to describe compatibility

## License

MIT

- Privacy: [PRIVACY.md](PRIVACY.md) (no telemetry) / Terms: [TERMS.md](TERMS.md)
