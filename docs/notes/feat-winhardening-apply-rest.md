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

## Proven, and where
Windows 11 test VM (build 26300, check only by the script's own table, so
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
* LSA protection, the firewall's two-step server profile, per-rule
  exclusions for the two reputation rules, and the harvest are not built.
* Firewall is tier 3, so the console still refuses it until step-up exists.
* Removing or adding a feature takes about a minute, and the script reads the
  feature list several times (a feature apply took three minutes on the VM).
* First apply warns "access list of the Hardening folder was set back"; an
  existing behaviour, not looked at here.
* No migration was needed.
