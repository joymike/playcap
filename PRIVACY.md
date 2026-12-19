# Privacy Policy

PlayCap enforces limits offline. No telemetry, analytics or crash reporting.

- With remote sync off, no account is needed. Settings and
  usage history stay on the Mac in `/Library/Application Support/PlayCap/`.
- Automatic updates are enabled by default and contact GitHub for release
  metadata and installer downloads, without sending PlayCap settings or activity.
  Administrators can turn this off in `update.conf`.
- If a parent enables [remote sync](remote/README.md), PlayCap sends diagnostic
  samples to the parent's Supabase project. Uploaded samples are recorded after
  setup and only while the monitored account is the active console user. They
  include time, front app name, age of last input, charged seconds, counting
  reason, why play ended, daily usage and cap status. This can include the names
  of non-game apps in the foreground. It does not upload keystrokes, clicks, screenshots, URLs,
  window titles or process IDs.
  Remote sync also reports the installed PlayCap version and last successful
  update check, as well as the configured daily limits, allowed hours,
  monitored account and apps, whether limits are enabled, and the input-idle
  threshold, regardless of which account is active.
- The dashboard needs a Supabase parent account. The Mac holds a separate
  device credential readable only by administrators. Access rules restrict
  reading and parent controls to the account that owns the device.
- Turning off remote sync or uninstalling PlayCap stops new uploads but does
  not delete what is already in Supabase. Parents can delete the registered
  device in their project to remove its activity and command history.

Purchases of the prebuilt package are handled by Gumroad; their privacy policy applies to the checkout only. PlayCap does not contact Gumroad.

You can verify all of this in the source code in this repository.
