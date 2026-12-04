# feat/logs-rest (P3: ADR-0060, ADR-0068)

Base: `release/1.0.0-rc.14`. Migrations: main `96602_log_device_purges.sql`; log store `96601_log_priority_stream.sql`, `96602_log_purge_device_org.sql`, `96603_log_device_status.sql` (the integrator renumbers).

## The two "verify" items
- **Saved log searches persist**: already built. They are rows in `eventlog_saved_searches` (migration 00132), up to 50 per person, under row-level security. Nothing built.
- **80% full notice**: not built; `eventlog_files_near_full` is the files store's. Built now (below).

## Built (for the changelog)
- Event viewer card: log use against its limit, the free space of the logs' disk (`crash.free` of a channel list, agent), a notice from 80% by what a full log does, and the settings Group Policy owns (`policy` on a channel, agent reads the EventLog policy key). A *Trend* button per count row (30 days by the day, from the computer's log).
- Two streams per device for collected logs: priority blocks first, each stream with its own position; an agent sends them apart only after the server says `streams: 2`, so an older agent or server works as before.
- The move dialog's purge offer: delete the earlier collected logs after 7 days, audited, listed and cancelable on the device's Logs tab, ends if the device returns, carried out by a worker, deletes only the old organization's logs of that device.
- Logging status on the Collected logs tab: Configure logging item by item and the state of `linux.file` (agent report, `log_device_status`, `GET /devices/{id}/collected-logs/status`).
- `logdetect`: a store restored from an older backup no longer counts its unhandled matches into alerts a second time.
- CI only (`scripts/e2e/bundle.sh`, `scripts/e2e/logreceiver`): ballast check (2 GiB, mode 600, random; warning path on a runner without room), syslog receivers (TLS, octet counting) on loopback and in a network namespace, webhook burst of 200.

## Proven where
- Tests: Go unit and integration (log store: streams, status; logsettings: due device purge; app: move with purge, list, cancel, return; logdetect: restored store), agent unit tests (spool streams, uploader, status), vitest (card, move dialog, trend, status), `GOOS=windows go vet`.
- A development machine: the receivers (TLS frame, 200-request burst) and the namespace and veth commands, run by hand. The ballast block and the whole of `bundle.sh` were not run; CI will.
- Not on a real Windows computer: the policy-key read and the free-space read in the channel list. No vCenter read was made.

## Added in the second pass
- Recent deliveries of a syslog destination (main migration `96603_syslog_deliveries.sql`): each batch sent or failed and each test message of a saved destination, last 50, a repeated failure once. `GET /api/v1/syslog-destinations/{id}/deliveries` and the organization's route; a *Deliveries* button on each row (platform and organization tabs). The test message stays in Edit.
- Per-source delay, last event and event count, reader failures (gaps) and blocks dropped: the collector writes `status.json` in the spool, the agent sends it with the status; shown under *Logging status*.
- Purge of an organization or site also deletes the devices' status rows (store migration `96604_purge_scope_status.sql`).
- A pending purge is shown read-only, with who asked and when, to the manager of the organization the device is in now; cancel stays with the old organization's manager.

## Not done, and why
- The bundle story step (`web/e2e-bundle/bundle.spec.ts`, destination, test message, Deliveries, receiver file) is typechecked but CI-only: it needs the whole bundle (Docker, ports 80/443, root), so it was not run locally.
- (Deliveries dialog: vitest added in `forwarding.test.tsx`.)
