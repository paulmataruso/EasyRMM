# fix/logcollect-and-agent-restart

Two defects from the Hyper-V skeleton proof on rc.20.

## 1. Log collection did not start (Windows)

**Cause.** Not the settings path. `logs.collect` reached the agent (a signed setting; the agent re-reads it every minute
in `superviseCollection`, no restart needed). On Windows that loop has nothing to start: the collector there is meant to
be a service of its own, `easyrmm-collect` (ADR-0060, slice 3), and **it was never built** (ADR-0060 lists it under "Not
built"). `collectPlan` runs with `canInstall = false` on Windows and no collector spool exists, so the step is "nothing",
and nothing is logged. On Linux the same loop installs and starts the collector's systemd unit. The log store and the
organization played no part. The device's agent log has no collector line, which fits.

**Not fixed by building it.** The Windows collector service is the whole of slice 3 (a virtual-account service, the
spool's access list, the channels' access when `logs.configure` is off, uninstall) and cannot be proven here without a
real build on a real Windows computer. Decided in review: make the product say so plainly now.

**Changed.**
* The agent tells the server why, in the collected-logs status it already sends (`collection: {state: "unavailable",
  detail}`), when `logs.collect` is on for a Windows computer and no collector runs. It clears it when the switch goes
  off or a collector runs.
* The server keeps it (`logstore` status; no migration, the status is stored as JSON) and the device's **Logs** tab shows
  an always-visible warning, "Nothing is collected from this computer", with the reason.
* `docs/operations/log-collection.md` says when collection starts (within a minute or two, no agent restart) and that
  Windows collects nothing yet.

**Not done.** The Windows collector service (ADR-0060 slice 3). Until it is built, no `windows.*` source, including
`windows.hyperv`, can be collected.

## 2. Restart agent

New device action **Restart agent…** on Windows and Linux (device page and the tree's row menu: the same item in both).
* Server: `POST /api/v1/devices/{id}/agent-restart {confirm}` (`server/internal/agentrestart`, `agentrestartapi`). Tier 2:
  needs `device.edit` at the site and the computer's name typed; audit action `device.agent_restart`; refused while
  the device's agent update is `updating`; an agent without the new capability `agent.restart` is told to update.
  It is a native job of the new kind `agent_restart` (migration `98900_agent_restart.sql`, to be renumbered).
  `Device.canRestartAgent` tells the console who may press it.
* Agent: native action `agent.restart` (`agent/cmd/easyrmm-agent/restartagent.go`). It refuses while the updater says it
  is updating (`update.Updater.Updating()`, new, safe across goroutines) or when the agent has no service. It writes a
  marker, asks the service manager to restart it five seconds later, and answers. The new process reads the marker and
  logs "the agent restarted as the console asked and is running again" (shipped to the device's agent log).
* The service manager does it, not the agent (`agent/host/restart*.go`). Linux: `systemd-run --no-block --collect
  --on-active=5s --timer-property=AccuracySec=1s systemctl restart easyrmm-agent.service` (a transient timer owned by
  systemd). Windows: a one-shot scheduled task as SYSTEM (`EasyRMM restart EasyRMMAgent`, no trigger, run on demand)
  that waits, runs `Restart-Service -Force` and unregisters itself. The start watchdog (ADR-0084) is the backstop.
* The watchdog task's registration shares one helper now, `registerTask`.

**Proven on real machines** (the mechanism only; no real agent build can be installed there):
* Linux VM 172.16.0.78 (systemd 255): `host.Systemd.ScheduleRestart`, called from inside a unit that restarts itself:
  scheduled at 23:11:20, the unit stopped and started at 23:11:26 with a new PID; the timer left nothing behind. A first
  run without `AccuracySec` fired after 10 s, hence the property. Test unit and binary removed.
* Win11 172.16.0.74: `host.WindowsServices.ScheduleRestart` (the real code, built for Windows) for the Print Spooler
  service: the task registered from the XML and ran, `spoolsv.exe` restarted about 6 s later, the task removed itself.
  The EasyRMM agent on that machine was not touched. Folder removed.

**Tests.** `agent/host` (command line, task XML, scheduler), `agent/cmd/easyrmm-agent` (handler schedules, refuses while
updating, a failure leaves no marker, "up again" said once), `agent/update` (Updating), server integration against
PostgreSQL (permissions, other site, name check, old agent, platform, signed native job, audit, refused while updating;
status of the collection reason), web (button, dialog, refusal text, tree menu, the Logs warning).
`GOOS=windows go vet ./agent/...` is clean.

**Not done.** No real agent build was run on Windows or Linux. The job's result says "scheduled", not "up again"; the
up-again line is in the device's agent log. No bulk restart.
