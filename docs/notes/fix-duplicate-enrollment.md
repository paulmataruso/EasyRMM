# fix/duplicate-enrollment

## Root cause (from the code; the host's logs were not read)

`easyrmm-agent install` (what `install.ps1` runs) on a machine whose state
folder was wiped enrolls anew, then `putProgram` copies the binary and
registers the service. It restarted the service only when the binary file
changed (`changed && statErr == nil`). Same build, so no restart: the old
process kept running with device `68ed6418` in memory and kept checking in
(`agent_last_seen_at`, and `last_seen_at` through the MeshAgent link, since the
MeshAgent node was still linked to that record). The new identity `ef28890d`
was written to disk but no process ran under it.

- Removal at 06:32 of `ef28890d`: `ForceRemove` kept its key in
  `retired_devices`; the uninstall instruction goes out in the answer to a
  heartbeat signed by that key. Nobody sent one until the old process restarted
  at the rc.14 upgrade (08:23), read `agent.json` (now `ef28890d`) and checked
  in as the retired device, so it uninstalled itself at 08:25. Server delivery
  is as designed; there was no bug to fix. The DC's scheduled module reads kept
  working because the old identity was still live.
- MeshAgent left half removed: `Manager.Remove` removed the service, then
  `os.RemoveAll` hit a `meshagent.exe` still held by a process.

## Built

- Agent: a new enrollment always restarts the service; the heartbeat loop
  restarts the process when the state folder names another device
  (`ErrReenrolled`); `Manager.Remove` ends processes running MeshAgent's
  program from its folder and retries the delete for 15 seconds, reporting what
  is left.
- Server: migration `97500_device_replaced.sql` (`replaced_at`,
  `replaced_by_device_id`, trigger keeps `agent_online_until` empty). The node
  link marks the older record replaced (`device.replaced` audit); an old
  process cannot take the node back. A replaced record is "leaving" (no
  alerts, no repair) and is excluded from offline policies. `Device.replaced`
  in the API.
- Console: "Replaced" badge in the list and device page, a banner with a link
  to the newer record, and a removal dialog that names the record (short id,
  enrolled, version, last check-in) and warns when the record is the live one
  and another has the same name.
- ADR-0050 amendment, "decided in review".

## Proven where

Tests only: Go integration on PostgreSQL (`replaced_integration_test.go`),
agent unit tests (`reenrolled_test.go`, install test, MeshAgent retry), vitest
(`removal.test.tsx`). Nothing was run on the vCenter VMs.

## Not done

- Matching on a machine id as well as the MeshAgent node: the agent reports no
  machine id today, so a re-enrollment before MeshAgent reports a node is not
  marked until the first heartbeat with a node.
- A MeshAgent that is still locked after 15 seconds is reported, not retried
  later.
