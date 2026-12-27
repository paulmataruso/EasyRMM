# ADR-0050: Removing a device

* Status: Accepted (2026-11-21).
* Refines: [ADR-0015](0015-enrollment-and-meshagent-delivery.md) (the
  agents a device carries) and [ADR-0031](0031-easypatch-agent-install.md)
  (the EasyPatch agent EasyRMM installs).

## Context
The console cannot remove a device. A decommissioned computer stays in
the device list, its alerts and its patching state, and its agents stay on
it until someone runs `easyrmm-agent uninstall` there and uninstalls the
EasyPatch agent by hand. Even then the device stays listed as offline, and a
device MeshCentral still knows comes back as a discovered one.

A device is up to three things, each with its own agent:

* **EasyRMM's device**, with the EasyRMM agent. `easyrmm-agent uninstall`
  removes the agent, its service and state, and MeshAgent; it does not tell
  the server. It cannot run from inside the agent's own service: stopping
  the service stops it partway (Windows), or kills its control group
  (Linux).
* **MeshCentral's node**, with MeshAgent. While the node exists, EasyRMM's
  sync lists it. MeshCentral's `removedevices` deletes a node and
  disconnects its agent, but a MeshAgent still installed creates the node
  again when it reconnects to its device group. `uninstallagent` answers
  nothing, and a connected MeshAgent acts on it only when it runs as the
  service MeshCentral's own installer makes; the MeshAgent EasyRMM's agent
  runs (`easyrmm-meshagent` on Linux, or its child process) ignores it.
* **The patching engine's endpoint**, with the EasyPatch agent. EasyRMM
  already removes those: `easypatch_removals` has the engine send the agent
  an uninstall job and revokes the endpoint if the agent has not gone after
  seven days ([ADR-0046](0046-what-one-product-retires.md)). The engine keeps
  the endpoint, revoked or decommissioned, for its history.

An agent whose device is gone gets `401 device_unknown` and keeps trying
for ever.

## Decision
* **Remove, then confirm.** **Remove device** on a device's page
  (`device.retire`, Site Administrator and up) asks the device to uninstall
  its agents. The device shows *Removing* until the EasyRMM agent confirms;
  EasyRMM then deletes it. Nothing about the device is deleted before that,
  so a removal that does not happen leaves a device someone can still see
  and remove by force. The request can be cancelled while nothing was
  confirmed.
* **The uninstall instruction is signed**, like an update instruction
  ([ADR-0027](0027-agent-updates.md)): a heartbeat answer carries it,
  signed with the job key, bound to the device, valid for minutes, under
  its own signature context. A job could not carry it: scripts stop with
  the agent.
* **The agent uninstalls from outside its service.** It saves the
  instruction in its state folder and starts `easyrmm-agent uninstall
  --removal` with it: as a transient systemd unit on Linux (as the EasyPatch
  agent does), as a detached process outside the service's job on Windows.
  An agent with no service (a container, Linux without systemd) does the
  same in its own process once it has stopped. The uninstaller checks the
  instruction again, removes the service, then MeshAgent, sends EasyRMM a
  signed report with the device key, and deletes the state and the agent's
  files; Windows deletes the running executable at the next restart. If
  the service cannot be removed, it reports what failed and starts the
  service again. A *removed* report is the confirmation, even of a removal
  cancelled meanwhile; a failure shows on the device, with **Ask again**
  and **Remove anyway**.
* **The EasyPatch agent is removed when the device is deleted,** by the
  path that exists: the delete adds its endpoint to `easypatch_removals`,
  the engine sends the agent an uninstall job, and revokes the endpoint if
  the agent has not gone after the grace period. A cancelled removal
  leaves patching untouched.
  On Windows the MSI's removal (never an upgrade) also deletes the agent's
  data folder (`%ProgramData%\EasyPatch`: state, outbox, logs, update logs,
  work and bundle folders), its program folder, and any folder of the same
  name under Program Files (x86). The one thing kept on purpose is the
  removal's own `msiexec` log, which is open until the removal ends
  (2026-12-03, ADR-0056).
* **MeshCentral's node is removed** when the device is deleted, after its
  MeshAgent was, so it does not come back as discovered. A connected
  MeshAgent is first asked to uninstall itself, up to three times a minute
  apart; then the node is removed regardless.
* **Force removal.** When the device does not confirm, because it is off,
  gone or its uninstall failed, **Remove anyway** deletes it at once and
  removes its node. EasyRMM keeps the device's id, its agent's public key
  and its MeshAgent node for 90 days. If that EasyRMM agent comes back, its
  heartbeat is answered with the uninstall instruction instead of
  `device_unknown`, and the agent removes itself and MeshAgent as above; a
  failure is asked again after an hour. If that MeshAgent comes back
  without it, its node is never listed and is removed again, at most once
  an hour: a node that returns belongs to a MeshAgent MeshCentral cannot
  uninstall. A device enrolled since then in the same site that reports
  the same MeshAgent node keeps it.
* **Devices only MeshCentral knows** (discovered, no EasyRMM agent) are
  removed at once, the same way: MeshCentral asks a connected MeshAgent to
  uninstall itself, which one installed with MeshCentral's installer does,
  the node is removed, and it is kept for 90 days.
* **Endpoints only the patching engine has.** The patching overview's list
  of endpoints with no EasyRMM device gets **Remove** (`device.retire` in
  the organization), through `easypatch_removals` as for a deleted device.
  The engine lists active endpoints only, so it leaves the list once the
  agent has gone or the endpoint is revoked.
* **Audited**: the request, its cancellation, a failure the agent reports,
  the removal (confirmed or forced), a removed agent's cleanup, and the
  removal of a patching-only endpoint, each with the device's name and who
  asked.

## Consequences
* A decommissioned computer leaves the console with its agents removed, in
  one action, and a computer that was off cleans itself up when it comes
  back.
* Removing a device deletes its alerts, inventory, metrics and job history
  in EasyRMM (they cascade). The audit log keeps what happened. The
  patching engine keeps the endpoint's history, revoked.
  Amended 2026-12-27 ([ADR-0019](0019-monitoring-and-alerts.md)): alerts are
  no longer deleted; they stay in the alert history under the device's name.
* Agents older than this release cannot follow the instruction. Their
  devices are removed by force, and `easyrmm-agent uninstall` cleans them
  up locally. MeshCentral cannot uninstall the MeshAgent they run; while it
  stays, its node is removed whenever it comes back, at most once an hour,
  for 90 days.
* A computer that stays off for more than 90 days after a forced removal
  keeps its agents; they get `device_unknown` from then on, and someone
  uninstalls them there.
* **Not covered**: removing an organization's or site's devices with it
  (sites with devices still cannot be deleted).

## Amended 2026-12-04 (decided in review): bulk removal
* **Remove devices** on the device list takes the chosen devices the person
  may remove (`canRemove`; any others are left out and the dialog says how
  many). `POST /api/v1/devices/bulk-removal` with `{deviceIds, force}` does,
  for each device, what the single route does: ask the agent to uninstall,
  or, with *Remove them now* (`force`), remove it at once. It takes 200
  devices at most and ignores a repeated id.
* **A second factor and a typed count.** The route needs step-up (the single
  routes do not: one device is easy to see; many are not), and the dialog asks
  for `remove N` typed, so that a list that changed under the person is noticed.
* **Each device on its own.** A device the caller may not remove, or that is
  gone, is listed with the reason and the others still are. Each device keeps
  its own audit record (`device.removal_request`, `device.remove`), and one
  record, `device.bulk_removal`, holds the counts and whether it was forced.
* Tests: `TestBulkDeviceRemovalAPI` (step-up first, a repeated and an unknown
  id, asked then forced, the audit counts) and `bulkRemoval.test.tsx`.

## Amended 2026-12-04 (decided in review): a computer enrolled again

Found when a computer was installed over a running agent: the installer
wrote a new enrollment, but the service kept running the old process, which
went on checking in as the old device. Two records looked alive, and
removing the one thought stale removed the live one.

1. **Installing over a running agent restarts it.** A new enrollment always
   restarts the agent's service, even when the build is the same, so the
   old process ends before the new identity runs. A running agent also reads
   the state folder before each heartbeat; when it names another device
   than the one the process runs as, the process restarts instead of
   checking in.
2. **The older record is marked replaced.** When a heartbeat reports a
   MeshAgent node that another enrolled record holds, the record that
   enrolled earlier is marked replaced (`replaced_at`, and
   `replaced_by_device_id` while the newer record exists), audited as
   `device.replaced`. A replaced record never counts as online (a database
   trigger keeps `agent_online_until` empty), opens no alerts and takes
   nothing back: its old process cannot take the node from the newer one.
   The console says so in the device list, on the device page (with a link
   to the newer record) and in the removal dialog. Matching on a machine id
   as well is not built.
3. **The removal dialog names the record**: short device id, enrolled date,
   agent version and last check-in, and warns in plain words when the record
   is the one checking in now and another record has the same name.
4. **Removal delivery is as designed.** A removal, forced or not, reaches an
   agent at its next check-in under the removed identity. It took two hours
   only because no process ran under that identity; nothing on the server
   delays it.
5. **A failed MeshAgent removal retries.** The agent ends processes that run
   MeshAgent's program from its folder, tries the delete again for 15
   seconds, and reports what is left when it still fails.
