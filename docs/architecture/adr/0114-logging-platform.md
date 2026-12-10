# ADR-0114: The logging platform: live tail, compaction, application discovery

Status: accepted, built (1.0.0-rc.36) (amends [ADR-0060](0060-collecting-logs.md))

## Context

ADR-0060 collects security and system logs from every computer, ships them in
signed compressed blocks, and keeps them in a second PostgreSQL as blocks with
hourly facts. The owner asked for a central logging module: search and filters
(organization, site, device, operating system, application, source, severity,
time), history, a live view that keeps its filters, device and application
views, and charts, with third-party application logs (nginx, Apache, BIND, DHCP,
Docker and others) collected with no installation or configuration.

The research (`research/log.md` of the 2026-12-10 batch) compared PostgreSQL
blocks, row-per-event PostgreSQL, TimescaleDB, ClickHouse, VictoriaLogs, Loki and
OpenSearch for 1,000 computers at about 17 million events a day. Every engine
carries that load; they differ in what they cost to run and whether tenant
isolation comes with them.

## Decision

**Keep PostgreSQL and the block store. Add no container.** EasyRMM already
enforces per-site row-level security and permission-stripped sensitive fields on
this store; another engine would mean reimplementing both and backing up two
stores. The gaps are closed on top of it:

1. **Live tail.** After a batch commits, ingest hands the events it already
   opened to an in-memory hub. Each subscriber (a browser holding
   `GET /api/v1/logs/stream`, server-sent events) gets the events its filters
   pass, from the sites its person may read as they were at subscribe time, with
   command lines only for those who hold `log.view_sensitive`. A subscriber that
   cannot keep up loses events and is told how many; ingest never waits for it.
   Limits: 200 views, 4 a person. The start is audited (filters and counts, never
   an event). The hub is process memory; with more than one server instance the
   answer is `LISTEN/NOTIFY`, which is not built.
2. **Agent follow.** The agents upload about once a minute, so a view of a few
   computers asks them to go faster. While a view that names (or narrows to) at
   most 25 computers is open, the server holds a 60-second lease on each, renewed
   every 20 seconds by the open stream, and sends it as `collectFollowUntil` in
   the agent's log instructions (the heartbeat answer and a `logs` push over the
   channel, ADR-0059). The agent writes the lease to a file in the collector's
   spool; the collector then reads, and the uploader sends, every two seconds.
   The agent clamps any lease to 15 minutes. A larger view follows nobody.
3. **Compaction and bloom filters.** Migration 90630 adds a bloom filter column
   to `log_blocks`. Ingest builds one for every block: the lower-cased three-byte
   windows of the message, code, field values and sensitive values, three bits
   each, at 8 bits a window (3 percent false positives). A text search, and a
   field filter, skips blocks whose filter lacks a window of the needle, in SQL,
   without reading or opening the block (`easyrmm_bloom_has`). An hourly job
   merges a device's small (under 400 events) blocks of one source and hour, once
   their end is two hours old, into blocks of at least 400 events, in one
   transaction that inserts the merge (with the highest of the sequence numbers,
   which is what repeat detection looks at, and `tx_id` 0 so the syslog
   forwarder never sends it twice) and deletes the originals through a
   `SECURITY DEFINER` function that deletes exactly the named blocks of one
   device (the runtime role still cannot delete). Facts and the hourly counts are
   untouched. The forward class is never compacted.
4. **Application catalog and zero-touch discovery.** The agent carries a static
   catalog (`agent/logcollect/catalog.go`) of the services it knows, with where
   each keeps its logs. Once a minute on Linux (every ten minutes on Windows,
   where channels are looked up with a program) the agent, which is root or
   SYSTEM, looks for what is installed and writes `apps.json` to the collector's
   spool. The collector reads what is there:
   * Linux services through the journal (`journalctl --unit`), as it reads the
     system journal; files (nginx and Apache error logs, access logs, Docker
     container output) through descriptors the agent passes over a new socket
     (`apps.sock`). The collector sends a source name, never a path; the agent
     opens only the files the catalog names for it.
   * Windows services through their event channels, and IIS, HTTP.sys and DHCP
     audit files by path, for which the agent gives the collector's service SID
     read access to just those folders.
   * File reading identifies a file by inode and a hash of its first 256 bytes,
     finishes a rotated file before the new one, and starts a truncated file over.
   * Defaults avoid volume: journals at warning and above (BIND and DHCP keep a
     short list of events whatever their level), error logs whole. Access logs
     (`*.access`), DHCP audit and Docker containers are off until an organization
     turns the source on with `logs.sources`; the daily device quota is the
     backstop. Access logs are kept seven days (`ClassFor`).
   * A message already in the journal is never also read from a file.
5. **Charts and views from the hourly facts.** `GET /api/v1/logs/overview`
   answers from `log_hourly_facts` and the blocks' summaries without opening a
   block: events over time by level, the busiest sources, applications and
   computers, and the commonest event codes (for ranges up to 14 days).
6. **Filters.** A search and the overview take `os` (windows or linux) and `apps`
   (application names). A source is `<os>.<name>[.<kind>]`; an application is the
   name of any source that is not one of the fourteen system sources.

zstd (L6) was left for later: blocks name their codec, so it needs no migration,
and the measured cost of DEFLATE does not call for it yet.

## Consequences

* A text search over weeks opens the blocks whose filters match, a small share of
  the month's rows; compaction cuts the rows by about twenty times in busy
  sources. Storage per month is expected to fall by the better compression of
  larger blocks, but that is to be measured on a real fleet (see the notes).
* The collector's redaction expressions ran on every line and were 75 percent of
  its CPU; a hint test now skips lines that cannot hold a secret (six times the
  throughput). The DEFLATE writer is pooled (less than half the allocation per
  block at ingest).
* Existing blocks have no filter and are always opened until compaction merges
  them; nothing is rewritten at upgrade.
* A device that is moved between organizations is compacted per organization and
  site.
* Open for later: `LISTEN/NOTIFY` for several instances; the quota counts
  compressed bytes by `received_at`, which compaction lowers a little for the day
  it merges.
