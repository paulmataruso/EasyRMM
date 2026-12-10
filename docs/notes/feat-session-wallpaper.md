# feat/session-wallpaper (owner item 6, BGInfo during remote sessions)

Spec: `lp/research/bginfo.md`. ADR: **0107** (next free on main at rc.35; integrator: resolve a clash). Migration:
`server/migrations/99300_session_wallpaper.sql` (`organizations.session_wallpaper`, default true; renumber).

## Built

* BG1 `agent/bginfo/`: render (Go image, basic bitmap font scaled with the screen, BMP out), state file (one entry per user,
  atomic write, written before any change), `Manager` (apply, maintain, restore, quiet time, orphan handling), Windows
  platform (WTS console user, `HKEY_USERS` capture and apply, helper launched with `CreateProcessAsUser` and a stdout pipe,
  protected DACL on the picture folder), the hidden `wallpaper-helper` subcommand, runner hook, uninstall restores first.
* BG2 server: `remote/desktopcount.go` counts the agent's desktop relays (`p=2`, named node) independently of the pacing
  wrapper; `agents/wallpaper.go` builds the heartbeat answer's `wallpaper` policy and wakes the agent over the channel on a
  change; wired in `app.go`.
* BG3 `organizations.session_wallpaper` through the tenancy service (audited as `sessionWallpaper`) and a checkbox in the
  organization edit dialog.
* Tests: manager scenarios on a fake desktop (non-persisting and persisting Windows; crash and restart; concurrent
  sessions; user's own choice; slideshow; user switch; signed-out user; failed set; missing original file); agentproto;
  runner; gateway counting; heartbeat policy and wake against Postgres; the org setting; web.
* Coverage floor `agent/bginfo 85` (measured 90.3; the Windows files are not in the Linux run). `golang.org/x/image` v0.46.0
  added (BSD-3), pinned low so `x/sys` and `x/text` were not bumped.

## Fact checked

Microsoft's `SystemParametersInfoW` page documents `SPIF_UPDATEINIFILE` ("writes the new system-wide parameter setting to
the user profile") and says nothing about whether `SPI_SETDESKWALLPAPER` persists without it. So the restore is built to be
correct both ways (ADR-0107 D5). The recommendation's "no `UPDATEINIFILE` makes it crash-safe by itself" is therefore used
as an optimisation, not relied on.

## Departures from the spec

* "Locked: skip" is not implemented: whether a locked console takes the change is unknown and cheap to test; the picture is
  simply set. The proof settles it.
* Spec said off by default; the owner's brief for this build says on by default: built on.
* The technician name is the latest redeemed desktop grant of the device in the last day (the gateway's relay does not carry
  the user).
* The agent keeps `SPI_GETDESKWALLPAPER` honest by recording what it reports right after our set (it may not report our
  picture) and by not relying on it for the restore.
* No Playwright spec: no new page; the dialog test is a vitest.

## What the real-machine proof must show (BG4, vCenter)

1. Win11 and Server 2025: open a desktop session; the picture shows within ~2 s; the fields are right; close it; the
   original is back within ~12 s. Compare `HKCU\Control Panel\Desktop` and `...\Explorer\Wallpapers` before and after
   (identical), and the wallpaper pixels.
2. Does `SPI_SETDESKWALLPAPER` without `SPIF_UPDATEINIFILE` write `Wallpaper` into the profile on Windows 11 and Server 2025?
   (Either answer must end clean.) Does a log-off during a session return the original?
3. A slideshow and Spotlight (Win11) user: restored, slideshow keeps running; our picture is re-set when Explorer advances.
4. Two technicians: closing one keeps the picture; closing the last restores. Reconnect inside 10 s: no flicker.
5. Kill the agent (service) mid-session and start it again: with the session open the picture stays; with it closed the
   original returns. Reboot mid-session.
6. Locked console, no user signed in, fast user switch, an RDP user on the same machine (never touched), a user who changes
   the wallpaper in Settings during a session (kept).
7. Helper launches in the console session on both OS versions (SYSTEM + `WTSQueryUserToken`); the picture folder's ACL lets
   the user read it; Defender does not flag it.
8. Uninstall mid-session restores.
