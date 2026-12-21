# Set up the parent dashboard

PlayCap still enforces limits locally when the Mac is offline. This optional
setup sends diagnostic samples to your own Supabase project. After setup you can
view them or manage daily limits from a phone or another computer.

## Upgrading an existing Mac

For the hosted PlayCap dashboard, once an installer supporting `--upgrade` has been
published on [GitHub Releases](https://github.com/joymike/playcap/releases/latest),
run the following from the parent’s Mac (replace the SSH destination if needed):

```sh
ssh -t dad@bosss-macbook-air.local 'f=$(mktemp) && trap "rm -f \"$f\"" EXIT && curl -qfsSL --proto =https --proto-redir =https https://raw.githubusercontent.com/joymike/playcap/main/remote/upgrade.sh -o "$f" && sudo /bin/bash -p "$f"'
```

Enter the child Mac's administrator password when prompted. The upgrade keeps
its current monitored account, limits, usage and history, enables automatic
updates, and configures remote sync. Copy the final 64-character **hash** into
the device registration step below; do not copy the Mac's device secret. If the
Mac is already paired with this project, its existing credential is kept.

## Set up Supabase

1. **Create a Supabase project.** The free tier is enough to get started. In its
   SQL Editor, run [supabase.sql](supabase.sql) once. In **Authentication →
   Users**, create and confirm a parent email/password account. Copy that
   user's UUID and disable public sign-ups in Authentication settings.
2. **Register the Mac.** On a computer you control, generate a device secret
   and print its SHA-256 hash:

   ```sh
   device_secret=$(openssl rand -hex 32)
   printf 'Device secret (keep private): %s\n' "$device_secret"
   printf '%s' "$device_secret" | shasum -a 256
   ```

   In the project's SQL Editor, substitute the parent UUID and just the
   64-character hash printed on the second line:

   ```sql
   insert into public.devices (owner_id, name, secret_hash)
   values ('PARENT-USER-UUID', 'Child’s Mac', 'DEVICE-SECRET-HASH');
   ```

   Keep the original secret private for Mac setup; do not paste it into the
   SQL Editor or include it in the dashboard.
3. **Enable sync on the child's Mac.** Install/update PlayCap normally, then
   from the admin account run `sudo playcap remote setup`. Paste the project
   URL, the **publishable** or legacy **anon** key (never a secret or
   service-role key), and the device secret when prompted. The device
   credentials are stored in a root-owned file with mode `0600`.
4. **Host and open the dashboard.** Make a copy of [dashboard/index.html](dashboard/index.html)
   and fill in the project URL and the same public key in its `config` block.
   Host it as a static HTTPS page (for example on GitHub Pages). In Supabase,
   go to **Authentication → URL Configuration**. Set **Site URL** to the
   hosted dashboard URL (for example, `https://example.com/playcap/`), and add
   that URL with `**` appended to **Redirect URLs** (for example,
   `https://example.com/playcap/**`). Use the hosted dashboard URL, not a
   local file, for invite and password-reset links to work.

   Only the dashboard shell and public project settings are visible without
   signing in; usage and commands are restricted to the registered parent's
   account. Sign in from a device you control, not from the child's browser.
   The dashboard loads Supabase's browser client from jsDelivr. Open
   `index.html?demo=1` for sample data with no cloud account.

## Reading the timeline

The timeline reports what the Mac sampled and why each tick did or did not
count. “No recent input” and “Game not frontmost” are not charged; “Used CPU
fallback” means the Mac couldn't confirm the normal activity signals and used
CPU usage instead. An end marker distinguishes the daily cap from curfew.
Samples include the frontmost app even when no game is running or enforcement
is off. They are collected only when the monitored account is active at the
Mac, not while another user is using it. A gap can also mean the Mac was asleep
or offline. Only the two most recent local log files are available for retry. Only
diagnostics recorded for the current pairing are uploaded. When transferring
a Mac to another parent, register a new device secret and rerun setup;
pending diagnostics from the previous pairing stay on the Mac.

Supabase deletes raw samples older than 30 days in a daily job at 03:17 UTC.
Older days can still show daily usage totals, but no longer have a timeline or
per-app breakdown. The job does not expire daily summaries. For existing
projects, apply the [tick retention migration](migrations/005_tick_retention.sql)
in the Supabase SQL Editor to enable this job.

Extra time, pausing or restoring the daily cap, and **Reset today** apply only on the
Mac's local day shown on the request. Dashboard controls become available
after the first sample for that day. Requests take effect when the Mac
checks in (normally within a minute while awake and online). “Pending” means
the dashboard has not received acknowledgement. An offline request that
reaches the Mac on a later day expires. Curfew still applies when the daily
cap is paused, and play continues to be counted. Restoring the cap can end
play if the cap has already been reached. **Reset today** sets used time to zero
without removing bonuses or the daily-cap pause, changing curfew, or deleting
activity history. The reset appears in the timeline if the monitored account
is active when it is applied. Existing deployments need
the [reset migration](migrations/001_reset_today.sql) and an updated Mac before
using this dashboard control. The device card also shows the installed PlayCap
version and last successful update check, when reported by the Mac. Existing
deployments need the [update status migration](migrations/002_device_update_status.sql)
before publishing this dashboard. **Settings on this Mac** shows the last
reported allowed hours, monitored account and apps, and input-idle threshold.
Use **Default daily limits** to set weekday and weekend minutes. The change
takes effect at the next Mac check-in and stays in effect until edited again.
Unlike today's controls, it does not expire while the Mac is offline. Apply
the [device settings migration](migrations/003_device_settings.sql) and
[default limits migration](migrations/004_default_limits.sql) to existing
projects before publishing this dashboard, and update PlayCap on the Mac.

Run `sudo playcap remote off` to stop syncing. Saved defaults remain on the
Mac; changes to today's cap still expire at midnight. To revoke this Mac's access and delete its uploaded
data and commands, delete its row in `public.devices` in the Supabase Table
Editor. Neither stopping sync nor uninstalling deletes cloud data.
