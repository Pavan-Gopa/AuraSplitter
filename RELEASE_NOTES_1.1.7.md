# AuraSplitter 1.1.7 — User Reliability

## Fixed

- **Check for Updates no longer fails as a bare GitHub HTTP 403.** The updater
  uses an ephemeral, cookieless session. On GitHub REST 403/429 it falls back
  to the public releases Atom feed and still offers the matching
  `AuraSplitter-<version>-arm64.zip`. Rate-limit and GitHub JSON messages are
  shown when a check cannot complete.
- **Cancel and Force Quit no longer leave Python/Metal running.** The detached
  backend watches the app process ID and shuts down (TERM → KILL on its process
  group) when AuraSplitter dies. After a cancel is acknowledged, progress stops
  immediately and a cancelled job does not show a Backend Error alert. Closing
  the window still leaves a menu-bar backend running; quitting the app does not.
- **FLAC stays FLAC.** Output format and FLAC compression (0–12) persist across
  launches. Built-in process presets no longer overwrite them. The engine writes
  `.flac` with ffmpeg `-compression_level`.

## Known limitations

- **F2 — stale task in Automation wizard (unchanged from 1.1.6).** A
  cancelled/failed wizard task can linger in the UI until the next action;
  backend busy-rejection still prevents duplicate execution.

## Upgrade notes

- Requires macOS 13.0+ (arm64).
- The in-app updater uses the `.zip` asset; the DMG is for manual install.
- Open the DMG and drag **AuraSplitter** into Applications. The notarization
  ticket is stapled into the DMG so Gatekeeper can verify offline.
