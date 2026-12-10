# The Logs page (the Search view of Logging)

**Logging** in the main menu ([Logging](logging-platform.md)) has a **Search** view that searches the logs the collectors read from your
computers ([ADR-0060](../architecture/adr/0060-collecting-logs.md)), across
every computer you may read logs of. A computer's own **Logs** tab does the
same for one computer. The page needs `log.view` and `device.view`.

## Searching

Choose what to look for, then **Search**. The tree on the left narrows the
search to an organization, a site or a computer (the same tree and right-click
menu as every other section; a group row searches its site).

| Filter | Finds |
|---|---|
| Time | The last hour to 30 days, or a range you choose (at most a year) |
| Organization, Site | Where the computers are |
| Source | One source, such as Windows security or Linux auth |
| Level | Errors, warnings, information or debug |
| Event codes | Windows event IDs, or Linux event names: `4625, 4740` |
| Text | A part of any field you may see, in any case |
| User, Address, Process, File hash, Service or task | A part of the fields that name that thing (**More filters**) |

Events come newest first. Each line has a summary for the event IDs the console
knows ("Sign-in by CONTOSO\alice from 10.0.0.5, type remote desktop") and the
event's own message for the rest. **Details** opens every field. An event that
records a change EasyRMM made itself says **Made by EasyRMM** and its cause: it
opened no alert ([Log detections](log-detections.md)).

Text from computers is shown as text. A search keeps the newest 2,000 matching
events; when the range holds more, it says so, and you narrow it.

## Searches that take longer

A search answers within ten seconds with what it found. A longer one goes on in
the background, with its progress ("200 of 400 blocks opened, back to ..."), and
you may leave the page. **Your searches** lists them: **Open** a finished one,
**Stop** one that runs, **Delete** one you are done with.

* Two searches can run at once for each person.
* A finished search's results are kept for an hour, and only its owner can read
  them. The searches live in the server's memory: restarting the server forgets
  them.
* All searches and exports of all organizations share one pool of workers (half
  the server's processors) and 512 MiB for opened blocks, in turn, so one
  organization's search cannot slow another's. Closing the page stops a search
  that was still in its first ten seconds.

A device and a day, or one user across the fleet for 30 days, finish in seconds.
Free text across a whole fleet's month is what the background search is for.

## Export

A finished search has **CSV** and **JSON lines** links: the same search, run
again, up to 100,000 events. A CSV cell that begins with `=`, `+`, `-`, `@`, a
tab or a carriage return starts with an apostrophe, so that a spreadsheet does
not run it. The file has a column for command lines and script text only when
you may see them somewhere in it.

## Who sees what

* You search only the sites where you hold `log.view`.
* **Command lines and script text** (Windows `CommandLine` and `ScriptBlockText`,
  Linux `EXECVE` and `cmd`) are removed by the server for a site where you do not
  hold `log.view_sensitive`, and a text search ignores them there, so that a
  search cannot be used to probe them. Exports leave them out.
* Each search and each export is audited (`log.search`, `log.export`) once for
  each organization whose events it returned, under that organization: the
  filters and the count, never the events or the text searched for.

## API

| Route | Needs | Does |
|---|---|---|
| `POST /api/v1/logs/searches` | `log.view` | Starts a search (the filters as JSON: `since`, `until`, `organizations`, `sites`, `devices`, `sources`, `codes`, `levels`, `user`, `address`, `process`, `hash`, `service`, `q`). Answers within 10 seconds with a search: `status` `done`, or `running` with `blocksDone` and `blocksTotal`. `429 searches_running` when two already run |
| `GET /api/v1/logs/searches` | `log.view` | Your searches, without their events |
| `GET /api/v1/logs/searches/{id}` | the search's owner | The search and a page of its events (`offset`, `limit` up to 200) |
| `DELETE /api/v1/logs/searches/{id}` | the search's owner | Stops it, or forgets it |
| `GET /api/v1/logs/searches/{id}/export?format=csv\|jsonl` | the search's owner | Runs it again for up to 100,000 events and sends the file |

## Troubleshooting

| What you see | What to check |
|---|---|
| "The log store is not available" | The log database is down or not yet migrated; the rest of EasyRMM works. A platform notice says so. It starts with the deployment and needs no step at the host ([The log store](log-collection.md#the-log-store)); on a deployment that came from rc.15 it starts after `setup.sh --upgrade` and `docker compose up -d`, or the console's Upgrade ([Upgrading from rc.15](upgrading.md#upgrading-from-rc15)) |
| No events for a computer you expect | Its collector and **Configure logging** are on ([Collecting logs](log-collection.md)), and its source is collected |
| "This range holds more than one search can open" | Choose a shorter range, a site or a source |
| "Two searches are already running" | Stop one in **Your searches**, or wait |
