# fix/meshcentral-db-growth

## Changelog
- MeshCentral's database no longer grows without bound: history expires after
  1 to 7 days (`dbExpire`), and a users list from an
  agent is de-duplicated (and ignored if over 500 different names) by a start-script preload. Existing data shrinks on the first
  restart after the upgrade. See docs/operations/remote-access.md.

## Findings (owner's host, read only, 2026-12-03)
- MeshCentral uses NeDB files, not MongoDB. Events, power, stats files were small
  (2.7 MB, 0.4 MB, 2.3 MB).
- `meshcentral.db` held 245 lines but 97 MB: one node record (rhel-veeam) with a
  `upnusers` array of 24,000 identical entries (0.77 MB), rewritten about every 2 s
  (88 MB at 05:17, 133 MB at 05:19, 140 MB at 05:20; ~20 MB/min). The array grew by one
  entry per write, so the agent adds an entry on each report. MeshCentral replaces
  the record in full on each `users`/`upnusers` report; the file is only compacted at
  start and daily. That is the growth.
- Not proven: why the Linux MeshAgent keeps adding entries (a likely cause is
  sessions of the backup tool that never close). The guard hides the symptom.

## Proven
- Go test: generated config holds `dbExpire`. Node test of the preload against a stand-in
  `common.js` (skipped if node is missing). shellcheck clean.
- Not run against a real MeshCentral container or on a host.

## Not done
- Whether the real MeshCentral 1.3.1 accepts `--require` through NODE_OPTIONS in its
  `--launch` child process (expected: yes, the env is inherited); check on the first
  deploy by watching `meshcentral.db` size after the restart.
- The agent bug itself (MeshAgent is upstream code).
