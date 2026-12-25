# ADR-0124: The server's own log in the console

* Status: Accepted (2026-12-25); built.
* Related: [ADR-0060](0060-collecting-logs.md) (logs collected from devices, a different thing).

## Context
The server writes JSON log lines to stderr, which only `docker logs` on the host shows. When an action in the
console seems to do nothing, the operator cannot see what the server did without a shell on the host, and every
operator task has to be doable in the web UI.

Nearly every line is the one for a web request. The warnings and errors that matter are a handful a day among
tens of thousands.

## Decision

1. **What is kept.** Every record of the server's own logger, at the configured level and above. A `slog.Handler`
   wraps the existing one: stderr gets exactly what it got before, and a copy goes to a queue. The default logger,
   which a few places write to, is pointed at the same logger, so those lines are recorded too; they are now
   written to stderr in the server's format instead of Go's plain one.
2. **Logging never waits.** The queue holds 10,000 lines; a writer inserts them in batches, every second or every
   500. A full queue drops the copy and counts it, and the console says how many were lost and since when. The
   count is the running server's and starts again with it.
3. **No loop.** The writer reports its own failure to stderr only, once per outage. It keeps the batch and tries
   again; rows the database refuses for what they hold are dropped and counted.
4. **Start and stop.** Lines logged before the database is open wait in the queue (the same 10,000). A start that
   fails before the database is open leaves them on stderr only, and so do the lines after the writer has stopped,
   among them "server stopped".
5. **Storage.** The `server_log` table of the main database: the log store (`EASYRMM_LOGS_DATABASE_URL`) is
   optional. Time, level, message, the attributes as jsonb, and request id, method, path, status and duration in
   columns. A line's message is cut at 4 KiB and its attributes at 16 KiB.
6. **Retention.** 14 days, and at most 1,000,000 lines so that something logging in a loop cannot fill the disk.
   The hourly maintenance removes the rest. Not configurable.
7. **Backups.** Losing the table is harmless. The documented `pg_dump` and the drill leave its rows out
   (`--exclude-table-data=server_log`). The updater's backup copies the database's files whole and so includes
   them; it has no way to leave one table out.
8. **Access.** Super administrators only, since the log spans every organization; the table has a system-scope
   row-level security policy. Reading it is not audited, as with the other platform pages' reads.
9. **Secrets.** No log call passes a password, token or key as a value today (the attribute keys in use were
   reviewed). The stored copy is checked all the same: attributes whose names say they are secrets, passwords in
   addresses, secret query parameters, bearer values, and the paths that are themselves the key (Quick Assist links,
   certificate authority backup downloads) are replaced with `[redacted]`. stderr is not changed.

## Not covered
The patching engine, MeshCentral, the keystore, the database and other containers write their own output. Reading
it from the server would need the Docker socket, which is root on the host: refused. A later way is for those
services to send their lines to the server.
