# ADR-0111: Session wallpaper (device details on the desktop during a remote session)

* Status: Built (1.0.0-rc.36); the real-machine proof is open.
* Asked for by the owner (2026-12-10, item 6): run Microsoft's BGInfo during a MeshAgent remote desktop session and put the
  original wallpaper back afterwards: exact restore, no permanent change, several concurrent sessions, unexpected
  disconnections and agent restarts, no interference with the user's desktop.
* Builds on: ADR-0025 (the gateway's desktop relay accounting), ADR-0059 (the agent channel's wakes), ADR-0070 (the
  heartbeat answer's per-device policy).

## Decisions

* **D1** No BGInfo. Its licence forbids redistribution (we could not bundle or serve it), it overwrites the wallpaper and
  keeps no undo, and it would be a third-party binary downloaded to every machine. The agent draws the picture itself
  (`agent/bginfo`: the Go image library and an embedded bitmap font, written as a BMP) from facts it has: name, addresses,
  operating system, uptime, and the organization, site and technician from the server. It works offline.
* **D2** The signal is the gateway's count of each device's open desktop relays (`remote/desktopcount.go`: counted from the
  agent's relay dial to MeshCentral until the connection closes; terminal and file relays are not counted). The heartbeat
  answer carries `wallpaper: {sessions, technician, organization, site}` while the count is above zero and the
  organization allows it. The server also wakes the agent through the channel when the count changes, so the picture comes
  and goes within a second or two; agents without the channel see it at the next heartbeat.
* **D3** One console, one wallpaper: the count is the reference count. The agent applies at the first session and restores
  when no answer has carried the policy for 10 seconds (a technician who reconnects within that time causes no flicker).
  Amended for rc.40: the picture is drawn only on a session a technician is viewing through EasyRMM, and each is restored when
  its viewing ends. A MeshAgent or Direct desktop shows the console session, so the heartbeat's `sessions` count draws on the
  console. A Remote Desktop app session that EasyRMM brokered (ADR-0107) counts as `rdpSessions` (the server counts sessions of
  kind device RDP whose agent stream is attached, and nudges the agent when that changes); the agent draws on an RDP session
  whose client address (`WTSClientAddress`) is 127.0.0.1, because its own relay dials 127.0.0.1:3389, so a brokered session is
  the only RDP session with that client (proved on a real machine). Another user's session, including their own RDP session
  from their own computer, is never touched, and neither is the console while only an RDP session is viewed. The state has one
  entry per user and session; a second session of a user whose settings are saved reuses that copy. Limit: a user who opens
  their own Remote Desktop to 127.0.0.1 while a brokered session is attached would be drawn on too.
* **D4** Setting and restoring. The agent runs as LocalSystem. It reads and writes the user's registry through
  `HKEY_USERS\<SID>` (the user is signed in, so the hive is loaded) and runs a short helper, `easyrmm-agent
  wallpaper-helper`, in the user's session (`WTSQueryUserToken` + `CreateProcessAsUser`) for the two calls that act on a
  session: `SPI_GETDESKWALLPAPER` (and the screen size) and `SPI_SETDESKWALLPAPER`.
* **D5** Exact save and restore, correct either way. Microsoft documents `SPIF_UPDATEINIFILE` only as "writes the new
  system-wide parameter setting to the user profile" and says nothing about what `SPI_SETDESKWALLPAPER` does without it, so
  the design does not depend on it. The agent never passes `SPIF_UPDATEINIFILE`; it saves the user's values first (the
  `Wallpaper`, `WallpaperStyle` and `TileWallpaper` values of `Control Panel\Desktop`, `Control Panel\Colors\Background`,
  every value under `Explorer\Wallpapers` (the slideshow settings) and under `DesktopSpotlight\Settings`), what
  `SPI_GETDESKWALLPAPER` returns (for a slideshow, its current picture) and a copy of `TranscodedWallpaper`, in a state file
  written before anything changes. To restore, it writes the saved values back whatever is in the profile, then sets the
  saved picture in the session. If Windows kept the change out of the profile, the first step is a no-op and a log-off
  already undid the picture; if it wrote our picture into the profile, the first step undoes that.
* **D6** Crash safety. The state file (`bginfo-state.json` in the agent's state folder; one entry per user) is the single
  record. At start the agent waits for the server's first answer: with the session still open it keeps the picture, with
  none it restores; if no answer comes in two minutes it restores. A user who is not signed in keeps their entry until
  they are. Uninstalling the agent restores first.
* **D7** The user's choice wins. If the user's `Wallpaper` value is neither the saved one nor ours, they changed it during
  the session: the agent lets go, and at the end removes only its own files. If Explorer replaced our picture (a
  slideshow), the agent sets it again at its next check (every 15 seconds).
* **D8** Setting: `organizations.session_wallpaper`, default on, changed by `org.manage` (since ADR-0142: `settings.manage`) in the organization's edit dialog,
  audited in the `organization.update` row's details (`sessionWallpaper`). It is per organization, not per device.
* **D9** The pictures are in the agent's state folder under `bginfo`, with a protected DACL: SYSTEM and Administrators full
  control, signed-in users read only (their own process must read the picture; nobody but the agent writes it).

## Not done, on purpose

* Multi-monitor layouts: the picture is the primary screen's size; a "span" wallpaper style would stretch it.
* A per-device or per-technician switch. (The field editor that was listed here is ADR-0142.)
* macOS and Linux: the feature is Windows only.
* Locked screens: the picture is set whether or not the session is locked (to be confirmed on a machine).
