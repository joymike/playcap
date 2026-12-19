# Privacy Policy

PlayCap runs offline by default. No telemetry, analytics or crash reporting.

- With remote sync off, no network requests or account are needed. Settings and
  usage history stay on the Mac in `/Library/Application Support/PlayCap/`.
- If a parent enables [remote sync](remote/README.md), PlayCap sends diagnostic
  samples recorded after setup to the parent's Supabase project: time, front
  app name, age of last input, charged seconds, counting reason, why play ended,
  daily usage and cap status. This can include the names of non-game apps in
  the foreground. It does not upload keystrokes, clicks, screenshots, URLs,
  window titles or process IDs.
- The dashboard needs a Supabase parent account. The Mac holds a separate
  device credential readable only by administrators. Access rules restrict
  reading and parent controls to the account that owns the device.
- Turning off remote sync or uninstalling PlayCap stops new uploads but does
  not delete what is already in Supabase. Parents can delete the registered
  device in their project to remove its activity and command history.

Purchases of the prebuilt package are handled by Gumroad; their privacy policy applies to the checkout only. PlayCap does not contact Gumroad.

You can verify all of this in the source code in this repository.
