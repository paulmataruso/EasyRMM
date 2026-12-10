# ADR-0109: WinUtil items on a Windows computer

* Status: Built (1.0.0-rc.36); not yet proven on a real computer (the proof is listed
  at the end of this ADR).
* Asked for by the owner (2026-12-10, item 3): "a native GUI for WinUtil while using the underlying script", with a plan for
  upstream updates. The rest is decided in review.
* Builds on: ADR-0017 (signed jobs), ADR-0028 (software catalog), ADR-0063 (job output), ADR-0090 (native job kinds),
  ADR-0094 (the script library: nothing is fetched when a script runs).

## Context

[ChrisTitusTech/winutil](https://github.com/ChrisTitusTech/winutil) (MIT) is a PowerShell tool whose window offers about 70
tweaks and toggles, optional features, fixes, a bloatware list, DNS providers and about 240 applications. It is launched with
`irm ... | iex`, which ADR-0094 forbids as a pattern. Its headless mode applies a list of keys, and has no undo, cannot drive a
toggle or a combo box, and runs the 1.3 MB compiled script. Run as SYSTEM, which every job is, `HKCU` is the SYSTEM profile: 25
of the 69 tweaks would change nothing for the person at the desk. Upstream assumes an interactive administrator.

## Decisions

* **D1 Vendor the data, not the program.** The six data files of one release tag (`tweaks`, `feature`, `applications`, `appx`,
  `dns`, `preset`) and upstream's `LICENSE` are committed under `server/internal/winutil/upstream/<tag>/`, with
  `UPSTREAM.json` (tag, commit, hash of each file, hash of the release's `winutil.ps1`, which is never run). The server
  embeds them and refuses to start if a file differs from its hash. EasyRMM never fetches or runs anything of upstream's when it runs.
* **D2 One catalog, generated tab.** A loader reads the files (upstream writes raw line breaks in its JSON strings; the loader
  escapes them inside strings only) into items with a key, label, description, group, kind (tweak, toggle, combo, feature, fix,
  appx, dns), reversible, checkable, needs-user, needs-restart, needs-internet, caution and server flags. The console draws the tab
  from `GET /api/v1/winutil/catalog`. Nothing is drawn by hand per tweak. A test fails when an upstream key is neither an
  item nor listed as left out with a reason.
* **D3 Our own runner.** `runner.ps1` (about 570 lines, ours, Windows PowerShell 5.1 or 7) re-implements what upstream's
  `Invoke-WinUtilTweaks` does: services, then registry values, then the script steps, then packaged apps and features. It
  applies, undoes and checks. A request carries keys: the server copies the entries out of the catalog into the job's body (the
  request, base64, then the runner), so the signed, hashed body is exactly what ran, and the agent never takes a script from a
  client. Upstream's `InvokeScript` and `UndoScript` strings run as script blocks, as upstream runs them; they are vendored and
  hash-checked. The three functions its data calls from its compiled code (`Invoke-WinUtilExplorerUpdate`,
  `Write-WinUtilLog`, `Invoke-WinutilThemeChange`) are defined by the runner, and a test fails when a script calls another.
* **D4 State and undo.** A check reads each registry value, service start type, optional feature or package and answers on, off,
  partly or not readable. An apply first keeps what the computer held (registry values per user, service start types); the
  server stores it with the item (`device_winutil_items.saved`). An undo gives it back, and falls back to upstream's
  original value when nothing was kept. An apply of an item already applied keeps the first copy, so a second apply cannot
  make the changed value the "original". A run where something worked is a succeeded run: each item's result, including its
  failure, is kept per item, so one failure does not lose what the others did.
* **D5 `HKCU` per user.** The runner lists the profiles from the profile list: users whose hive Windows has loaded
  (`HKEY_USERS\<SID>`), users who are signed out (their `NTUSER.DAT`, loaded for the run and unloaded), and the default
  profile that new users are made from. A registry step on `HKCU:` is written to each. A script step that uses a user's own
  profile (`HKCU:`, `$Env:LocalAppData`, `AppData`, `UserName`, `OneDrive`) is run once per profile with the `HKCU:` drive
  pointed at that user's hive and those variables set to that profile. No process is started in a user's session.
  Windows Explorer is told once at the end of the run (a settings-changed broadcast; a restart when an item says so).
* **D6 Applications through the package jobs.** The list's winget or Chocolatey ids go to the existing software job
  (`software.manage`), one job for each package. The runner has no installer of its own.
* **D7 Our own versions of upstream's compiled buttons.** Windows Update reset, network reset, NTP pool, system repair,
  OpenSSH server, and the Ultimate Performance plan are 5 to 30 lines each in the runner, by key. Left out, with the reason
  shown in the console: the entries that download and run something when they run (the Adobe host list, O&O ShutUp10++,
  the PowerShell profile, the winget reinstall), AutoLogon (it stores a password), the Control Panel launchers (they open
  a window on a screen), and the ISO tools, which are out of scope.
* **D8 Safety.** `winutil.run` (Site Administrator and above, at the site) is required for apply, undo and check; reading what
  is known needs `device.view`. An apply or undo needs the person's agreement; the items that can remove something the
  computer relies on (Edge, OneDrive, Copilot and Recall, BitLocker) also need the computer's name typed. One run is open on a
  computer at a time. A restore point can be made first, and a run stops without changing anything if it cannot be made. A
  Windows Server is offered features, fixes, DNS and applications, and sees the rest read only. Every run is an audit
  record `device.winutil` with the action, the catalog tag and commit, the keys and the hash of the body.
* **D9 Updates are a pull request.** `.github/workflows/winutil-sync.yml` runs weekly and by hand. It runs
  `scripts/winutil-sync.sh`, which reads the latest release and vendors its data files, runs the catalog's tests, and opens a
  pull request. The tests refuse an upstream key nobody classified, a script that fetches or evaluates internet text (unless a
  person reviewed it and added it to a table, with the reason), a call to an upstream function the runner does not define,
  and an edited vendored file. A person reads the diff; merging pins the release.

## Not done, on purpose

* DNS over HTTPS templates (`dns.json` has them) and upstream's "Fastest" DNS, which benchmarks over the internet.
* MicroWin, the ISO and USB tools, and the Control Panel launchers.
* Undo of the debloat list and of the deletions: a removed package or deleted file has nothing to put back.
* A run in a user's session (`CreateProcessAsUser`): nothing in the catalog needs one.

## Proof on a real computer

Not yet run: apply, check and undo of one item of each kind (a tweak, a toggle, a feature, a fix, a DNS provider, an
application) on Windows Server 2019, 2022 and 2025 and on Windows 10 and 11, as SYSTEM through the agent, with a signed-in user
(for the items that write to `HKCU`) and with none.
