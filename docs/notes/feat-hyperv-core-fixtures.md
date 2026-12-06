# Hyper-V walking skeleton: real-host proof S1 to S14 (rc.20)

Branch `feat/hyperv-core-fixtures`, from `origin/main` (rc.20). Run on 2026-12-05 against EasyRMM 1.0.0-rc.20 on the
owner's host, driven through the product's API (API key for reads and tier 1 and 2 actions, the "Claude Test" org admin
with step-up for tier 3). Test host: `easyrmm-test-hyperv`, EASYRMM-HV, 172.16.0.85, Windows Server 2025 Standard
Evaluation 24H2 (build 26100), PowerShell 5.1, Hyper-V module 2.0.0.0, device `785d69be-b5a6-45aa-af02-329f343b6381`
in DHI Technical Services. vCenter snapshot `pre-skeleton` taken before the first change and kept.

## What this branch adds

* `core/testdata/real/`: new real outputs (VMs running, a Tasks list with real jobs, a filtered list page, the host with
  a running guest). The Off-state outputs were re-captured and equal the committed ones.
* `lifecycle/testdata/real/`: 17 real outputs of the lifecycle scripts (every success, `vm_state`, `not_found`,
  `no_integration`, `vm_running`, and a delete that deletes and one that keeps a shared parent).
* `core/testdata/enums.txt`: the enum values, integration-service IDs and CIM job and status codes of S3. It is not in
  `real/` because `realtest.Parse` requires every file there to belong to an action.
* `realoutput_test.go` in each package (`realtest.Parse`). The one in `core_test.go` moved to `core/realoutput_test.go`.

Fixtures are the raw stdout of the generated scripts (`scripts/<action>.ps1`, fed the params as JSON on stdin) run
directly on the host over WinRM as `EASYRMMTEST\Administrator`. That is setup, not the product: the agent runs them as
SYSTEM. The same actions were also run through the product (table below), and the results agree.

## Step table

| # | Expected | Seen | Evidence | Result |
|---|---|---|---|---|
| S1 | `hyperv` role present, tab shows, module toggle hides it, no job sent | Role `hyperv` `present`, `enabled: true`. Org toggle off: `enabled: false`; `hyperv.status` then answers 404 `not_found`, no run created. Toggle on: back. | `GET /devices/{id}/roles`; `PUT /organizations/{org}/windows-modules/hyperv` 204 twice. The tab itself is UI, not looked at in a browser. | PASS (API level) |
| S2 | Overview equals `Get-VMHost`; cluster none; Server Core false; volumes | 4 logical CPUs, 12883906560 bytes, VM and VHD paths, NUMA true, enhanced session false, version 12.0, `cluster.node` false, `serverCore` false, volume `C:\` 137.9 GB free of 160.2 GB. All equal the direct `Get-VMHost`, `Get-Volume` and registry reads. | runs d6452a85 (status, 13.7 s), 47a19130 (inventory, 9.5 s) | PASS |
| S3 | Enums, integration-service GUIDs, `Msvm_ConcreteJob` and status codes captured | `VMState` (Off 3, Running 2, Saved 6, Paused 9, Saving 32773 ...), `VMOperationalStatus`, heartbeat, replication, switch, checkpoint, start and stop actions; the six integration-service GUIDs (Shutdown `9F8233AC-BE49-4C79-8EE3-E7E1985B2077`, Heartbeat `84EAAE65-...`, Time Sync `2497F4DE-...`, VSS `5CED1297-...`, KVP `2A34B1C2-...`, Guest Service `6C09BB55-...`); `Msvm_ConcreteJob.JobState` 2 to 12 (7 Completed, 8 Terminated, 9 Killed, 10 Exception), `JobType` map, `Msvm_ComputerSystem.EnabledState` and `OperationalStatus`; `ConvertTo-JobState` in `core/src/lib.txt` agrees. Job properties include `TimeBeforeRemoval`, `Cancellable`, `PercentComplete`. | `core/testdata/enums.txt` | PASS |
| S4 | VM list and detail of both guests; import and `Get-VM` times | Rows and detail correct (gen 2, 1 GB and 512 MB static, `hv-guest-1` differencing disk on `hv-guest-1.vhdx`, 1 checkpoint, `parentCheckpointId` set; both on `EasyRMM-Test-Internal`). `Import-Module Hyper-V` 424 ms warm; `Get-VM` 1187 ms first call; cold `powershell` import plus `Get-VM` 2624 ms. Through the product: `vm_list` 11.7 s, `vm_get` 6.7 s and once 18.2 s, `tasks` 3.7 s, `status` 13.7 s end to end. | runs f8d03ba5 (vm_list), 67a6b290, 5af177d3 (vm_get) | PASS |
| S5 | Start, save, start, pause, resume `hv-guest-2`; each state; job IDs | Off, running (job 0a56a331), saved (d002aa10), running (cb0d32da), paused (b2ac1c00), running (0f50f691). Host `Get-VM` agreed after each. 8.8 to 13.8 s each. | runs 266085f5, 2af3ce46, 4dc9ebd9, 4e8d97a1, 01b4306d | PASS |
| S6 | Shut down with no OS gives `no_integration`; VM still running | `no_integration`, host state still Running. | run 4484a024 (5.9 s) | PASS |
| S7 | Turn off and reset with step-up; once without: 401 `step_up_required` | Without step-up (org admin session, and the API key): 401 `step_up_required`, VM still Running. With step-up: reset ran (uptime back to 5 s, job 0e1707b2), turn off ran (Off, job f2b80139). | runs c928bead, bb2563ed | PASS |
| S8 | `InitiateReboot` restart on a guest with an OS | No guest has an OS (wave 1 creates one). On the no-OS guest `vm_restart` answers `no_integration` (run 969fe824). | | SKIP |
| S9 | Tasks show a job with percent during a save | A save of a 1 GB running VM took 2.3 s on the host (`Saving`, type 14, 20 %, 76 %, 40 %), shorter than one Tasks read (4 to 6 s), so no read caught it. A setup-started 40 GB fixed `New-VHD` (`Virtual Hard Disk Creation`, type 1, `Msvm_StorageJob`) was seen by Tasks twice with `state: running`, 8 % then 13 %. | runs f8a29c44, 11f8b1b7 | PASS (long job substituted for the save) |
| S10 | Restart the agent service during S9's job; the job finishes | The job was running (13 %). A temporary library script `Restart-Service EasyRMMAgent -Force` was run through the product (job 5d575a3e): run failed "The agent stopped while the script ran". The service stopped at 21:57:31 and did not start again by itself (the script died with it). The `EasyRMM start EasyRMMAgent` scheduled task started it at 22:00:01. The job finished at 21:58:34 while the agent was down (40 GiB file, `JobState` 7). A Tasks run queued during the outage ran when the agent was back: `completed`, 100 %. Agent PID 2580 afterwards. | job 5d575a3e, run 942e2a7a | PASS |
| S11 | An agent update requested during a VMMS job proceeds at once | The product cannot request an update when the agent is current: `POST /devices/{id}/agent-update` gives 409 `agent_current`. The agent restart of S10 was done during the job instead. | | SKIP (not testable; S10 substituted) |
| S12 | Stop `vmms`: `hyperv_service_stopped` after grace; start it, it clears; lifecycle snapshots dropped, inventory and health kept | `status` answers `serviceState: stopped`, `host: null`, `counts.total: 0`; `vm_list`, `inventory` and `tasks` fail with `hyperv_not_running`. After 11.5 min (grace 10 min) **no alert was raised**: the device's only alert stayed `defender_tamper_off`. No Hyper-V alert kind exists in rc.20 (docs: "not yet written"). After `Start-Service vmms`, `status` and `vm_list` succeed. Stored inventory (21:35:36) was kept throughout; `vm_list` and `vm_get` had no stored snapshot (dropped by the earlier lifecycle actions). | runs cb2383a1, ec7ef53d, f0184615, 6175f8c1, b960c116, c2499621 | FAIL (alert not built) |
| S13 | Remove `Hyper-V-PowerShell`, then Install tools with step-up; tab recovers without a restart | Removal: `RestartNeeded` No. `status` `tools: missing`, `toolsFeature: available`; `vm_list` and `inventory` `module_missing`. `tools_install` with step-up: `{installed: true, restartNeeded: false}` in 85.4 s. `status` and `vm_list` work at once. Agent PID unchanged (2580). | run f9e78ea6 | PASS |
| S14 | Event channels exist; collection shows `windows.hyperv` | `wevtutil el` lists `Microsoft-Windows-Hyper-V-VMMS-Admin` and `-Worker-Admin` (both enabled; also the Operational, Analytic, Networking and Storage channels). Both hold warnings (Worker 18603 at 21:48:57, VMMS 12520). Collection: `logs.collect` was 0 for the device, so nothing was collected. It was set to 1 on this device only (and cleared afterwards). In 13 minutes nothing arrived (`sources: []`) and no collector started, so `windows.hyperv` was not seen. | `GET /devices/{id}/collected-logs` | PARTIAL (channels PASS; collection not shown) |

## Defects and observations

1. **No Hyper-V alerts (S12).** `hyperv_service_stopped` and the other kinds in the ADR's section 8 table are not
   registered in rc.20 (`grep` finds only `hyperv_vm_crashed` in `logdetections.go`). `docs/operations/hyper-v.md` says
   so. The S12 expectation cannot pass until the alerts are built.
2. **Collection did not start (S14).** With `logs.collect` on for the device, nothing was collected in 13 minutes, the
   collector service never appeared, and `collected-logs/status` stayed at its 22:00:03 report. Not traced. It may be
   the agent restart at 22:00 or a missing step; it needs a look by whoever owns log collection before S14 can be
   proven.
3. **`vm_restart` says "shut down".** The `no_integration` message for a restart reads "cannot be asked to shut down"
   (fixture `hyperv.vm_restart.no_integration.txt`). Minor.
4. **Tasks retention is 5 minutes, not an hour.** Every `Msvm_ConcreteJob` and `Msvm_StorageJob` seen had
   `TimeBeforeRemoval` `00:05:00`, so Windows removes a finished job after 5 minutes. `Get-JobRows` keeps ended jobs for
   an hour and the docs say "for an hour after", but nothing older than 5 minutes is ever there. (S18 was not run; this
   is a first reading of its value.)
5. **Progress is not monotonic.** One `Saving` job reported 20, 76 and 40 per cent. A progress bar must not assume it only
   grows.
6. **"Merge in Progress" rows.** Tasks shows a `Merge in Progress` (type 50) job for `hv-guest-1`, the VM with a
   differencing disk, after most starts and saves. Probably real, but it reads as an alarm.
7. **Stopped `vmms` shows zero VMs.** `status` returns `counts: {total: 0}` and `host: null` while two VMs exist. The
   console should show "unknown", not 0.
8. **No product way to restart a healthy agent service.** The built-in "Restart a service" script refuses the agent's
   own services, Repair answers `nothing_to_repair`, and a script that restarts the agent kills itself between stop and
   start. The restart in S10 was only completed by the watchdog task, 150 s later. Not a Hyper-V defect.
9. **Latency.** End to end, a read costs 4 to 18 s and an action 6 to 21 s, most of it outside the script (the script's
   own `Import-Module` and `Get-VM` take about 1.6 s). `vm_get` of `hv-guest-2` once took 18.2 s against 6.7 s for
   `hv-guest-1`.
10. **Volumes.** `status.volumes` lists only `C:\` because every default path is on C:; the guests live in `C:\HyperV`.

## Setup and cleanup record

* Setup outside the product: `Uninstall-WindowsFeature Hyper-V-PowerShell`; `Stop-Service vmms`; a 40 GB `New-VHD`
  in `C:\HyperV\phv-s` (removed); three throw-away VMs `phv-s-tmp1..3` with disks in `C:\HyperV\phv-s-del` (all deleted,
  folder removed; one through the product with step-up); `Remove-VMSavedState hv-guest-1` and `Stop-VM -TurnOff` to
  return the guests to Off. Staging only in `C:\Windows\Temp\EasyRMM-phv-s-*` (removed).
* Product state touched: org module toggle (off then on), a temporary org script (deleted), device `logs.collect`
  (set then cleared).
* End state: both guests Off, `test-checkpoint-1` kept, `vmms` Running, `Hyper-V-PowerShell` Installed, all three agents
  Running. vCenter snapshot `pre-skeleton` kept.
