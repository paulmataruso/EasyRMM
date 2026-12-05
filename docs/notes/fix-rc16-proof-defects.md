# fix/rc16-proof-defects

## Changed (for the changelog)
- Fixed: the Linux agent no longer sets `/usr/local/bin` to 0700 on install and upgrade. `host.Protect` refuses shared
  system folders (`/`, `/bin`, `/sbin`, `/usr/bin`, `/usr/sbin`, `/usr/local/bin`, `/usr/local/sbin`, `/opt`) and the
  install skips it for them. Guard test: `agent/host/shared_test.go`.
- Repair: at start on Linux, a root-owned `/usr/local/bin` with mode exactly 0700 is set to 0755, once (marker
  `usr-local-bin-repaired` in the state folder), and logged as a warning that ships with the agent logs. ADR-0084 amended
  ("decided in review").
- Fixed: the log collector unit failed with 226/NAMESPACE where `/var/lib/easyrmm-hardening` did not exist. All
  `InaccessiblePaths` entries now have the `-` prefix. (203/EXEC came from the 0700 folder.)
- Fixed: Chocolatey uninstall passes `--remove-dependencies` (7zip.install is no longer left behind).
- Fixed: the registry owner reader answered in 23 s with a 15 s deadline. The deadline was passed, but gpresult (12 to
  19 s) plus the reader's other work ran over it. A request with no audit subcategory (every registry prepare) now skips
  gpresult: registry owners come from the resultant set of policy, preferences from the extensions' history.
- Fixed: auditd enriched records (`res=1<GS>AUID="..."`) are split on 0x1d; interpreted values are fields `auid_name`
  etc.; `op` and `gid` are fields now.

## Proven where
- Defect 1 and repair: unit tests, plus `easyrmm-test-linux-b` (172.16.0.79): the repair run as root changed
  `/usr/local/bin` 0700 to 0755 once, a second run did nothing, Protect refused. A full `install` was not run (it
  enrolls through the server's API, which was off limits).
- Defect 4: Win11 VM 172.16.0.74, read-only, staged in `C:\Windows\Temp\EasyRMM-r16fix-b2` (removed): reader 23.0 s
  before, 8.6 s after with a 15 s deadline; answer `none` instead of `cannot_tell`.
- Defects 2, 3, 5: tests only.

## Not done
- A prepare with audit subcategories still runs gpresult within the deadline (cannot_tell on a cold domain member).
- The auditd `key` masking in the proof notes was not looked at.
- `TestWindowsHardeningScript` fails on this checkout before and after the change (line endings); not touched.
