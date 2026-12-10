# WinUtil on a Windows computer

Every Windows computer with the EasyRMM agent has a **WinUtil** tab. It offers the items of Chris Titus Tech's
[WinUtil](https://github.com/ChrisTitusTech/winutil) (MIT licence) in the console: nobody opens PowerShell or runs
upstream's window, and nothing is downloaded when a button is pressed. Design: ADR-0107.

## What is in the tab

| Tab | What it is | Undo |
|---|---|---|
| Tweaks | Registry, service and script changes: telemetry, services, Edge and OneDrive removal, Explorer settings, and so on | Yes where upstream gives one, marked "Cannot be undone" or "Undo is partial" where not |
| Toggles | Switches: dark theme, file extensions, hidden files, taskbar alignment, Multiplane Overlay, long paths | Yes |
| Features | Windows optional features (Hyper-V, WSL, Sandbox, .NET 3, NFS, legacy media) and boot-menu settings | Features: yes |
| Fixes | Windows Update reset, network reset, NTP pool, system repair, OpenSSH server, Ultimate Performance plan | Only NTP pool, OpenSSH server and the performance plan |
| Debloat | Removes packaged apps (Get Help, Feedback Hub, Xbox pieces, Bing apps and so on) | No |
| DNS | Sets the DNS servers of every connected adapter to a provider, or back to DHCP | Yes (back to DHCP) |
| Applications | About 240 applications, installed with winget or Chocolatey | Uninstall in the Software tab |

Each item shows what the last run read or left: **On**, **Off**, **Partly**, **Failed** (with the reason), **Applied by
EasyRMM** (for an item with nothing to read back), and badges: *Every user*, *Restart needed*, *Needs internet*,
*Caution*, *Can break something*, *Cannot be undone*. *Check this tab* reads the whole tab; the presets (Standard, Minimal,
Advanced, upstream's own lists) select items.

## Who may

* Reading what is known: `device.view`.
* Apply, undo and check: `winutil.run`, held by Site Administrators and above, at their sites.
* Installing applications: `software.manage`, as for any package.
* An apply or undo asks the person to confirm. Edge, OneDrive, Copilot and Recall removal and the BitLocker item also ask
  for the computer's name.
* One run at a time on a computer. A second one is refused with "Another WinUtil run is open".
* Windows Server: Features, Fixes, DNS and Applications work; Tweaks, Toggles and Debloat are for client editions and are
  read only, and a server request for them is refused.

## What happens on the computer

1. The job body is the request (item keys and the entries from the pinned catalog) and the runner; it is signed like any job.
   The Jobs list shows it as **WinUtil**; the output of a run is under *Output* in *Recent runs*.
2. *Make a restore point first* creates a restore point; if one cannot be made the run changes nothing.
3. For each item the runner keeps what the computer held, changes it, and reads it back.
4. Settings that belong to a person are written to **every user's profile**: users who are signed in, users who are not (their
   profile is opened for the run and closed again), and the default profile that new users start from.
5. Windows Explorer is told once at the end that settings changed, and restarted when the item needs it (it comes back at
   once).
6. Nothing restarts the computer. Items marked *Restart needed* take effect at the next restart.

**Undo** gives each value back to what the computer held before EasyRMM applied the item. When EasyRMM never applied it,
undo writes upstream's own default.

## What is left out, and why

The tab ends with *Left out of WinUtil's list*. They are entries that download and run something when they run (the Adobe
host list, O&O ShutUp10++, the PowerShell profile, the winget reinstall), AutoLogon (it stores a password), and the Control
Panel launchers (they open a window on a screen). EasyRMM runs nothing it has not pinned.

## Upstream updates

`.github/workflows/winutil-sync.yml` runs every Monday and by hand. It vendors the newest release's data files into
`server/internal/winutil/upstream/`, runs the tests, and opens a pull request. Read the diff of `tweaks.json` and
`feature.json` (what scripts changed), then merge. What EasyRMM runs changes only when that pull request is merged and the
server is upgraded. If a new upstream key is not classified, or a script now fetches something, the tests fail on the
pull request: add the key to `omittedKeys` or `ownFixes`, or to `reviewedInternet` with the reason, in
`server/internal/winutil/catalog.go`.

By hand: `scripts/winutil-sync.sh [tag]`, then `go test ./server/internal/winutil/`.

## Audit

Each run writes `device.winutil` with the action, the catalog tag and commit, the item keys, whether a restore point was
asked for, and the SHA-256 of the body that ran. Installing applications writes the software job's own record.
