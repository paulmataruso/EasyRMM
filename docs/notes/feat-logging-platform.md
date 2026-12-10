# feat/logging-platform: build notes (2026-12-10)

Spec: `research/log.md` (L1 to L7), owner item 4. Operator guide: [Logging](../operations/logging-platform.md). Decision: ADR-0107
(the next free number on main when this was built; the integrator renumbers if it clashes). Migration: logstore `99100_log_bloom_compaction.sql`
(the integrator renumbers).

## What is built

| Package | State |
|---|---|
| L1 live tail | Server hub fed by ingest after commit; `GET /api/v1/logs/stream` (SSE); lease-based agent follow over the heartbeat answer and a `logs` channel push (`collectFollowUntil`); agent writes the lease to the collector's spool, the collector reads every 2 s and the uploader sends every 2 s; Live view with pause/resume, 5,000-event ring, 300 drawn at a time, a look back at 10 minutes. |
| L2 charts | `GET /api/v1/logs/overview` from the hourly facts and the blocks' summaries; Overview, Applications and Computers views (SVG chart with a data table, legend, tooltips). |
| L3 compaction and bloom | Bloom filter on every block at ingest, SQL function `easyrmm_bloom_has` used by the fleet search, a device's search and field filters; hourly compaction job (10 minute budget) with `SECURITY DEFINER` delete. |
| L4 Linux catalog, rotation | 15 sources; journal units plus files through a new `apps.sock` that passes only catalog files; inode + first-256-bytes fingerprint and copytruncate in the shared `Audit` reader. |
| L5 Windows catalog | DNS Server, Directory Service, DFS Replication, DHCP Server channels; HTTP.sys error log; opt-in IIS W3C and DHCP audit files; the agent gives the collector's SID read access to those folders. |
| L6 zstd | Not built (see departures). |
| L7 measure | Benchmarks (below); the real-fleet measurement waits for the machine proof. |
| Module | Main nav item and page renamed Logging, five views, filters in the URL (organization, site, computer from the tree; time, OS, application, source, severity, text). |

Also: `logredact.Text` skips text that cannot hold a secret (see Measurements); `logblock.Seal` pools its DEFLATE writer; `*.access` sources are
kept seven days (`ClassFor`); `agentproto.AppLogSources` makes the new sources tunable in `logs.sources`.

## Measurements (this dev host, Xeon E5-2670 v2, 16 threads; collector pinned by its unit to 1/5 CPU on real machines)

Collector pass over 20,000 events of four sources (`BenchmarkCollectorPass`):

| | before the redaction hint | after |
|---|---|---|
| events/s | 5,300 to 5,900 | 29,000 to 37,000 |
| CPU (user + GC) per 1,000 events | not measured (76 % of the profile was the redaction expressions) | 46 ms |
| heap at the end | 17 to 19 MiB | 14 MiB |

At the research's load (200 events/s average, 1,000 at peak) that is about 1 % of one core on average, under 5 % at the peak, against the unit's
20 % cap. `TestCollectorMemoryStaysUnderItsLimit` pushes 500,000 events through 30 passes: peak heap 17 MiB (the unit allows 256 MiB, the runtime
limit is 160). Building a block's bloom filter costs about 3 microseconds an event (`BenchmarkBuildBloom`: 1.2 ms for 400 events).

Server ingest (`BenchmarkIngest`, one connection, Postgres 18 in Docker on the same host, a request of 8 blocks of 20 events, 40 distinct event
codes): 610 events/s (260 ms a request) before pooling the DEFLATE writer, 710 events/s (225 ms) after; 10.6 MB to 3.9 MB allocated a request.
The time is the database's round trips: each block makes one insert, one upsert for each hour and level, and one upsert for each distinct event
code of the block (`recordEvents`, the daily counts of ADR-0060), which dominates here. The server runs 8 connections, so concurrent agents scale
past this; the research's 1,000 events/s at peak is within reach of about 2 concurrent requests. Batching the code counts into one statement per
block is the obvious next step and was not done here.

## Departures from the spec

* **zstd (L6)** not built: gzip's cost is not the limit (collector CPU is dominated by what it was before, not compression) and the research marks
  the gain as a vendor claim. Blocks name their codec, so it can be added without a migration.
* **Live view "virtualized list"**: a window of 300 rows with "Show more" instead of a virtualized scroller. Rows open to variable heights; the
  newest are on top, so there is no scroll-follow to manage.
* **Compaction target**: blocks are merged per device, source and hour into blocks of at least 400 events (the last of an hour may be smaller).
  The research said about 400. Uploads are every minute (`agentproto.CollectedEvery`), not ten seconds, so fleets seldom have twenty-event
  blocks: the gain depends on the real block size, which the machine proof must measure.
* **Bloom filter**: a filter of three-byte windows (substring-safe), not whole tokens, because the existing search is a substring search and a
  token filter would give false negatives for it. About 1 byte per window rather than the research's 1 KB a block.
* **SQL Server ERRORLOG** (research L5) not collected: the file is UTF-16 and SQL Server's errors are in the Application log, already collected at
  error level.
* **Follow** covers views of at most 25 computers; a wider view waits for the agents' minute (the page says so).
* The live view needs one server instance (in-process hub).
* The quota counts compressed bytes by `received_at`; a merged block keeps the latest `received_at` of the blocks it replaces, so the day's
  count falls a little for blocks merged within 24 hours (merging happens two hours after the hour ends).

## Facts checked from primary sources

* PostgreSQL `get_bit(bytea, n)` numbers bit 0 as the least significant bit of the first byte (the filter writes `byte[n/8] |= 1 << (n%8)`;
  an integration test fails if they disagree).
* journalctl's `--unit` accepts glob patterns (`postgresql@*.service`).
* The Windows channel names for the DHCP Server role ("Microsoft-Windows-DHCP Server Events/Admin" and "/Operational"), "DNS Server",
  "Directory Service" and "DFS Replication" are from Microsoft's documentation and **not** confirmed on a machine: HV2 has none of those roles.
  A channel that is absent is simply not found (the agent checks `wevtutil gl`).

## What the real-machine proof must show

1. **Linux VM** (nginx, bind9, isc-dhcp-server, docker installed): the Applications view lists them within about two minutes of the agent
   starting, with no configuration; `journalctl`-read sources and the nginx error log both arrive; the nginx access log is absent until
   `logs.sources` turns it on, then arrives; a `logrotate` run (create and copytruncate) loses and repeats nothing; the collector stays
   under its limits (`systemctl status easyrmm-agent-collect`).
2. **Windows server** with IIS, DNS, DHCP and Active Directory (a domain controller VM on vCenter): the channels arrive; HTTP.sys errors
   arrive; after `logs.sources` enables `windows.iis.access` the collector reads the W3C files (the folder grant worked); channel names are right.
3. **Live lag**: open Live on one computer and write a log line; measure the time to the browser (expect about 2 to 5 seconds), then close the
   view and check the agent returns to its minute within a minute or two.
4. **Real volume** per kind of computer (the ADR-0060 assumptions were never measured): events and compressed bytes a day, from Overview and
   `/api/v1/logs/usage`, and the block count before and after compaction on a fleet that has run for a day.
5. **Search speed**: a text search over a week of a real fleet before and after compaction (blocks opened, in the search's progress line).
6. Behind nginx or any proxy: the stream is not buffered (`X-Accel-Buffering: no` is sent) and survives idle (a keep-alive comment every 15 s).
