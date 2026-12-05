# feat/windows-log-collector

ADR-0060 slice 3: the Windows collector service, `easyrmm-collect`. Branched from main (rc.20).

## What changed (for the changelog)

* **Windows computers now collect logs.** When `logs.collect` is on, the agent installs and starts the Windows service
  **EasyRMM Log Collector** (`easyrmm-collect`) within a minute or two, no agent restart, and removes it (with its spool
  and the access it was given) when the switch goes off or the agent is uninstalled (MSI included). Before, the
  setting did nothing on Windows.
* The service is the agent's own program: `easyrmm-agent collect --windows-service --spool <dir>`, run as the virtual
  account `NT SERVICE\easyrmm-collect` (not SYSTEM). A service account reads a channel if the channel's access list
  names it, so the agent adds the account's SID with read access (`wevtutil sl /ca:`) to each collected channel; owners
  (Group Policy) still win. Where Configure logging is off, the agent does it itself (`logconfig.GrantCollector`, recorded
  as `collect.access.*`, put back by `UndoCollector`; Configure logging's hourly undo does not touch these).
* The spool, `%ProgramData%\EasyRMM\Collect`, is made by the agent: SYSTEM and Administrators in full, the collector's
  account read/write/delete, nothing inherited (`host.ProtectSpool`; the agent's state folder is not readable by it).
* The agent re-checks the service every minute: starts it if stopped, fixes its configuration hourly, and restarts it
  once when the agent itself starts, so that an updated agent and its collector run the same build.
* Reading: the existing `winevents` channel reader (`EvtQuery` after the cursor's record ID), with one addition: a log
  that was cleared and numbers again from the start (cursor past the log's newest record) is read again from its start.
  The cursor is persisted in the spool, so a restart or reboot neither loses nor repeats events.
* Sending is unchanged: the agent's uploader (batching, backoff, size and rate caps, the server's per-block store) sends
  the spool's blocks.
* Health: a collector service that is not running while collection is on shows in the status the agent sends as a failing
  reader, `service:easyrmm-collect`. The service's own log is `collector.log` in its spool.
* Uninstall: `uninstallAll` removes the service and spool first; `removeLeftovers` also removes an empty `Collect` folder.
* `host.Service` gained `Account`; `host.Paths.CollectorService`, `host.ProtectSpool`, `logcollect.RunService` and
  `OpenLog` are new. Coverage floor `agent/logcollect 78` added.

## Decided

* Virtual account, not SYSTEM. SYSTEM is not needed: the Security log is readable by an account its access list names.
  Proven on the runner (the test below reads Security's event 1102 through it).
* No MSI change: the MSI owns no service (the agent makes its services); its uninstall already runs the agent's uninstall.
* ADR-0060 amended under slice 3 ("as built, the service"): record-ID cursor, not a pull subscription; at-least-once on a
  crash between the block write and the cursor write; no filtering-platform filter; health as a reader.

## Proven, and where

* Unit tests (Linux CI): the supervisor against a fake service manager and a fake `wevtutil` (install, account, args,
  restart on agent start, hourly resync, failure said once, removal, uninstall), `GrantCollector`/`UndoCollector`,
  cleared-log reset and resume-without-repeat, the log file, leftovers.
* Windows CI (`backend-tests.yml`, job "Agent tests on Windows", steps "Log collector service ..."):
  `TestWindowsCollectorServiceOnARealComputer` installs the built program as the service through the agent's own step,
  checks the account and Security's access list, writes ten Application errors and clears Security (1102), uploads the
  spool with the real `logcollect.Uploader` to a stub endpoint, stops the service, writes five more events, starts it
  again, and checks every event arrived exactly once and no source/record repeated; then removes it and checks the service,
  spool and access list are gone, and a leftover check follows. `TestProtectSpool...` checks the folder's access list.
* **Not proven on a real computer** (needs a release): the owner's computers, domain members with Group Policy log access,
  the MSI uninstall removing the service, an agent self-update restarting the collector, the CPU cap on a flood.

## For the integrator: reconcile with `origin/fix/logcollect-and-agent-restart` (44a5cdaf)

That branch says "collection unavailable" on Windows because this service did not exist. This branch replaces that state:

1. **The status flag.** Drop `collectionStatus(goos, held, on, running)` and its caller (`logStatus.setCollection`) from
   `logstatus.go`/`collect.go`, or reduce it to "collection is on and the service could not be installed" (the agent's
   log has the reason: "the log collector could not be started"). `agentproto.CollectionStatus` / `CollectionUnavailable`
   can stay for that use. Its `collect.go` hunk touches the same loop as mine (`superviseCollection`): keep both loops'
   changes, my `wc.ensure/off` calls go before the plan switch.
2. **The Logs tab warning** ("Nothing is collected from this computer"): keep the component, but it must no longer show
   for Windows when the service runs; with the flag reduced as above it follows the status automatically. Update its test.
3. **The docs line** in `docs/operations/log-collection.md` ("Windows collects nothing yet"): delete it; this branch adds the
   "The Windows collector" section above "Where to see what it did". Keep that branch's sentence on how soon collection
   starts (it matches: within a minute or two, no restart).
4. `agent/host/restart_windows.go` (Restart agent) is unrelated; the collector's service restart on agent start does not
   conflict with it.
