# feat/hyperv-host: WP-H, host settings, service restart, health and alerts

Branch `feat/hyperv-host` from `int/hyperv-w1` (d448f9ac). ADR-0099 sub-section: "WP-H" under "Amended 2026-12-13: wave 1 as built". No new ADR, no migration, no new permission.

## What is built

| Action | Tier | Permission | Notes |
|---|---|---|---|
| `hyperv.host_set` | 2, computer's name typed | `hyperv.manage` | default VM and VHD folders (each must exist; all checked before the first change), NUMA spanning (`restartNeeded`); **not** enhanced session mode; `old` and `new` as text; drops `hyperv.status` only |
| `hyperv.service_restart` | 2, computer's name typed | `hyperv.manage` | refuses `jobs_running` (VMMS job, open journal entry, live host hold) and `clustered_host`; names no drops, so every Hyper-V snapshot goes |
| `hyperv.health` | read, fresh 5 min, schedule 1 h | `hyperv.view` | VM states, heartbeat, replication, autostart, 20 oldest checkpoints; at most 20 offenders per kind with the whole count |

Alert kinds (`host.Alerts()`, wired by P0 into `hyperv.AlertKinds()`): `hyperv_service_stopped` (status, grace 10 min, critical, on), `hyperv_vm_critical` (critical, on), `hyperv_heartbeat_lost` (grace 60, warning, on), `hyperv_checkpoint_old` (days, default 7, warning, on), `hyperv_replication_unhealthy` (critical, on, not applicable without replication), `hyperv_autostart_vm_off` (grace 60, warning, **off**).

Web: Overview's Host card gets **Settings** and **Restart Hyper-V service** (only for `hyperv.manage`, disabled offline); a warning with a restart button after a NUMA change.

## Departures

0. Enhanced session mode is not a `host_set` setting: rc.40's `hyperv.host_enhanced_session` (from `fix/hv-console-fill`) is the one way to change it. **The rc.41 integrator should place rc.40's Overview toggle next to the host Settings button on the Host card.**

1. `health` calls `Import-HyperV` first (the brief's text did not say; `TestEveryScriptImportsFirstExceptTheTwoThatDoNot` and the stand-in runner both need it). With the service stopped it refuses `hyperv_not_running` and stores nothing; `hyperv_service_stopped` reads `status`, and the VM alerts treat the old snapshot as unknown.
2. `hyperv_checkpoint_old` threshold is 1 to 100 days, not 1 to 365: `monitoring.RegisterModuleAlerts` bounds every module threshold at 100. Not changed (not mine).
3. The health lists the 20 oldest checkpoints (oldest of each type per VM, replica types out) with the age at read time; the alert counts those past the threshold. A full list means "at least".
4. The Go fixtures for the three results are synthetic (`host_test.go`); no `testdata/real` exists until the proof runner makes one.
5. Real `service_restart` runs once in the Windows CI case (a started VM with no OS beside it), which restarts `vmms` on the hosted runner.

No hvlib defect found.

## Proof sheet (real machine; the proof runner fills **Seen**)

| Id | Step | Expected | Seen |
|---|---|---|---|
| P-H1 | Settings: set both folders to existing folders on another disk; read back on the Overview | Both show the new paths; the audit has old and new; no restart notice | |
| P-H1 | Settings: a folder that does not exist; a folder in `C:\Windows` | `path_refused`, nothing changed (also when the other path was good) | |
| P-H1 | Settings: change NUMA spanning | Result says restart needed; the notice and its button show | |
| P-H2 | Restart Hyper-V service with two running VMs | Service back to running; both VMs still running; Overview, VM list and health read again by themselves | |
| P-H2 | Start a checkpoint or an export, then restart the service at once | `jobs_running`, nothing restarted | |
| P-H2 | Open (leave) an operation journal entry, then restart | `jobs_running`, nothing restarted | |
| P-H2 | On a cluster node (if one is ever available) | `clustered_host` | |
| S12 | `Stop-Service vmms` and wait 10 minutes | `hyperv_service_stopped` opens (critical); starting the service clears it | |
| P-K3 | Make a checkpoint, change its policy to 1 day (or wait seven days) | `hyperv_checkpoint_old` opens and names the VM; deleting the checkpoint clears it | |
| P-K4 | Run a VM with no integration services | No heartbeat alert (no contact is not lost) | |
| P-K5 | Cut the VM's heartbeat (stop the guest's heartbeat service) for 60 minutes | `hyperv_heartbeat_lost` opens. **Flag if not hit** | |
| P-K6 | A VM in a critical state (a VHD on a disk that went away) | `hyperv_vm_critical` opens. **Flag if not hit** | |
| P-L1 | Health on a host with 500 VMs | `health` answers in under 300 s, under 58,000 bytes; counts are whole, 20 listed per kind | |

Unproven: Server 2016 to 2022, Server Core, a cluster node, replication (`hyperv_replication_unhealthy` needs a replicating VM), and the real heartbeat and critical-state alerts (a setup-made condition is needed).
