# feat/winhardening-apply-rest

## For the changelog
Windows hardening (ADR-0054) now applies and undoes the firewall's logging,
state and default inbound action, Defender preferences and SmartScreen,
attack surface reduction rules, Windows features, and four custom settings
(UAC on with `uac-enable`, Remote Desktop's NLA and encryption level, the
Print Spooler with `spooler-off`). Before, these were report-only.

* Undo restores the exact before-state; a firewall value that was not
  configured goes back to not configured.
* Defender and attack surface reduction are only made stronger. A write
  that changes Defender's running mode or Tamper Protection is put back.
  A rule blocks only once EasyRMM's agent folders are excluded.
* Fixed two defects in the first W2 code, found on the first real run:
  every apply was refused as check only (an array holding an empty array),
  and the manifest could not be saved on Windows PowerShell 5.1 (null
  backup name).

Second part (the harvest and the rest of W2):

* Firewall changes (tier 3) are made from the console with the computer's
  name typed and step-up. The server already had the sessions' step-up
  check (`SetStepUp` in `internal/app`); the old note saying it did not was
  stale. An end-to-end test (`TestWindowsHardeningFirewallNeedsStepUp`)
  shows the 401 `step_up_required`, the step-up, and the job; stale
  "not built yet" texts are fixed.
* **The harvest** (ADR-0054, Evidence over weeks) is a scheduled task, run
  hourly by SYSTEM from the script's copy in a mode `harvest` the server
  never sends. It collects what two guards need, with continuity, gaps,
  limits and an end date: a server firewall's allowed ports (14 days) and
  LSA's CodeIntegrity 3065/3066 events (7 days). Not collected: the NTLM,
  SMB1 and built-in Administrator guards (those modules do not apply yet).
  A module's result and the console show days covered, gaps and values.
* **Server firewall, two steps** (`firewall-server`): step one turns the
  profile on with inbound allowed, allowed-connection logging at 32,767 KB
  and the harvest; step two (14 days, or `ports-checked`) allows what the
  harvest saw and what listens, then blocks and ends the harvest.
* **LSA protection**: `RunAsPPL` 2 on Windows 11 22H2 and later; the first
  apply starts the harvest (and audit mode where off), a later one judges
  (7 days, no 3065/3066, Smart App Control not on unless `lsa-unaudited`).
  It says it needs a restart and never restarts. `lsa-uefi-lock` is refused
  (value 1 cannot be undone remotely).
* **Per-rule exclusions for the two reputation rules** as policy values
  (the enabling value and `ASROnlyPerRuleExclusions\<rule>`), honoured by
  Defender and waiting for every agent to have started after them before
  `asr-block` blocks. Undo removes them.
* Undo now puts records back in the reverse order they were written; extra
  records of a setting have ids `<setting>#<name>`.

## Proven, and where
Second part, on the same VM with temp copies of the script (support forced
to full; the 7 and 14 day windows shortened to about 26 seconds; for the
firewall the Win11 was told it is a server, which is a stand-in). Compared
with a baseline taken first and after; the installed agent was not touched
and the VM was not restarted:

* Firewall two steps: step one, the harvest's real task started by
  `Start-ScheduledTask` (result 0) reading the real `pfirewall.log`
  (ports 22, 5357 and the discovery ports), continuity across runs without
  a gap, step two (43 allow rules, Public set to Block, task gone), confirm,
  then undo back to the baseline (Public off, nothing configured, 4096 KB).
  To get real log lines the Private profile's logging was switched on by hand
  and back off, and the log file emptied (it was empty before).
* LSA protection: `RunAsPPL` and `RunAsPPLBoot` were removed by hand first;
  the first apply started the harvest, a real run recorded the boot and
  audit mode and CodeIntegrity's newest record (no plug-in events), the
  second apply wrote `RunAsPPL` 2 and reported restart needed, undo removed
  it, and the two values were put back by hand (2 and 2).
* Reputation rule: exclusions written and shown by `Get-MpPreference`, the
  wait while a stand-in agent process (a copy of `ping.exe`) started before
  them, then the block after it was started again, then undo (rule and
  exclusions gone). The agents' files list was replaced by the stand-in.
* The flow harness (all new steps, with the log parser on real files with
  NUL padding) on Windows PowerShell 5.1.

Left on the VM that is not as before: two firewall rules more than the
baseline (499 against 497; none is in EasyRMM's group, and someone else
restarted the EasyPatch agent at 07:39, which may explain them), and the
two empty Defender policy keys were removed by hand.

First part: Windows 11 test VM (build 26300, check only by the script's own table, so
the proof used a temp copy of the script with support forced to full, run
from `C:\Windows\Temp`; the installed agent was not touched). Applied and
undone, one item of each kind, the VM compared with a baseline taken first
(firewall registry, Defender preferences, RDP, features, tasks, folder):

* Firewall: `firewall-public-log-dropped`, `-log-size`, and
  `firewall-public-enabled` with 43 allow rules created and removed
  (497 rules before and after).
* Defender: `defender-pua`, `defender-network-protection`.
* Attack surface reduction: a block rule and two audit rules, removed again.
* Feature: TFTP (enabled by hand first, disabled again by hand after).
* Custom: `rdp-encryption`.

The only difference left is the order of a registry value in the firewall's
Logging key (same value), from my first experiment. The PowerShell flow
harness (`testdata/windows-flow-harness.ps1`) now covers all kinds, run on
the VM's Windows PowerShell 5.1; CI runs it on PowerShell 7.

## Not done
* Not run on a real computer: `uac-on`, `rdp-nla`, `printing-spooler`,
  SmartScreen, a server's firewall, a feature on a server, the guard timer
  with these kinds. They are covered by the harness only.
* `TestWindowsHardeningApplyKindsAsSystem` is new and skips on the VM
  (check only); it has not run in CI.
* Not run on a real computer in the second part: a real server (the
  firewall's two steps ran on the Win11 told it is one), audit mode being
  turned on (it was on already), a log rotation or a gap (harness only),
  the harvest over its real 7 and 14 days, the list of the agents' files
  as an update runs them (only the four installed files are listed), the
  guard timer with these steps.
* Not done: LSA with a UEFI lock (value 1; refused), a kernel debugger
  check for LSA's audit events, the harvest of the NTLM, SMB1 and built-in
  Administrator guards, Server 2025's value 2.
* Undo leaves the two empty policy keys of the exclusions behind, as it
  does for other policy values.
* Removing or adding a feature takes about a minute, and the script reads the
  feature list several times (a feature apply took three minutes on the VM).
* First apply warns "access list of the Hardening folder was set back"; an
  existing behaviour, not looked at here.
* No migration was needed.
