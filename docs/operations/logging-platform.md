# Logging

**Logging** in the main menu is one place for the logs the agents collect from
your computers ([ADR-0060](../architecture/adr/0060-collecting-logs.md),
[ADR-0107](../architecture/adr/0107-logging-platform.md)): their own system and
security logs, and the logs of the services the agents find installed. Nothing
is installed or configured on the computers. The page needs `log.view`; command
lines and script text show only for people with `log.view_sensitive`.

The tree on the left narrows every view to an organization, a site or a computer.
The filters at the top (time, operating system, application, source, severity)
live in the address, so a link keeps them and every view reads the same ones.

## Views

| View | What it is for |
|---|---|
| **Overview** | How much was logged, by hour or day and by level; the busiest sources, applications and computers; the commonest event codes. Names open the search with that filter set. |
| **Search** | Finds events in any range up to a year, newest first, with the filters of [The Logs page](logs-page.md) plus operating system and application. A long search goes on in the background. Export gives CSV or JSON lines. |
| **Live** | The events as they arrive, under the same filters, plus text. **Pause** freezes the list while events keep arriving behind it; **Resume** shows them. The newest 5,000 are kept, 300 shown at a time. |
| **Applications** | What the agents found installed (nginx, Apache, BIND, DHCP, Docker, PostgreSQL, MySQL, Postfix, Dovecot, Fail2ban, Samba, CUPS, IIS, DNS, Active Directory, DFS Replication, DHCP Server) with events, errors and warnings; opens the search or the live view for one. |
| **Computers** | The computers that logged most in the range, with their errors and warnings. |

### How fast the live view is

The agents send about once a minute. A live view that names a computer, or a
site or organization with **up to 25 computers**, asks those agents to send
every two seconds while it is open (it says "Following 3 computers"); events then
arrive within a few seconds. A wider view shows events as each computer sends them.
Closing the view ends the request after at most a minute. The look back it opens
with (the last ten minutes, up to 100 events) is a search that is not kept.

## What is read, and what is not

The agent looks once a minute (Windows: every ten minutes) for the services in
its catalog and starts reading the ones it finds:

| Application | Linux | Windows |
|---|---|---|
| nginx, Apache | the journal of the unit, and the error log file | |
| BIND, DHCP (isc, Kea), Docker, PostgreSQL, MySQL and MariaDB, Postfix, Dovecot, Fail2ban, Samba, CUPS | the journal of the unit | |
| IIS | | HTTP.sys errors (`LogFiles\HTTPERR`) |
| DNS Server, Active Directory, DFS Replication, DHCP Server | | the service's event channels |

To keep the volume down, services are read at **warning and above**; BIND, DHCP
and Fail2ban keep a short list of events whatever their level; web servers'
error logs are read whole. These are **off until you turn them on**, per
organization, site or computer, in the agent setting `logs.sources`:

| Source | Contains |
|---|---|
| `linux.nginx.access`, `linux.apache.access`, `windows.iis.access` | web access logs (kept seven days) |
| `linux.docker.containers` | what containers write (the 16 newest files) |
| `windows.dhcp.audit` | the DHCP Server audit log |

```json
{ "sources": { "linux.nginx.access": { "enabled": true, "exclude": ["200", "204", "301", "302", "304"] } } }
```

(An access event's code is the response status, so `exclude` leaves the routine
answers out and keeps the 4xx and 5xx ones.) Any source can be
turned off the same way (`"enabled": false`), and up to ten of your own can be
added. The daily limit per computer ([Log collection](log-collection.md)) still
applies. A message the journal already holds is never also read from a file.

Files are read with the computer's own rotation in mind: a rotated file is
finished before the new one, a file that was emptied (copytruncate) is read from
its start, and a file that took the place of another with the same inode number
is told apart by its first 256 bytes.

## Storage and speed

Logs stay in the second PostgreSQL, as compressed blocks. An hourly job
merges small blocks, and every block carries a small filter of the text in it,
so a search for a word does not open blocks that cannot hold it. After the first
upgrade, old blocks are opened as before until the job has merged them (about
two hours behind now, ten minutes of work a run).

## Measuring what it costs

Benchmarks live with the code:

```
go test -run '^$' -bench CollectorPass -benchmem ./agent/logcollect/
go test -run TestCollectorMemoryStaysUnderItsLimit -v ./agent/logcollect/
EASYRMM_TEST_DATABASE_URL=... go test -tags integration -run '^$' -bench Ingest ./server/internal/logstore/
```

The collector benchmark reports events a second, CPU per thousand events
(user and garbage collection) and the heap it held; the ingest benchmark reports
events a second and per event for a request of eight blocks. Figures from the
build are in [the build notes](../notes/feat-logging-platform.md); the unit's
limits are a fifth of a processor and 256 MiB.
