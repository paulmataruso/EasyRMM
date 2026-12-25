# The server log

**Settings, Server log** shows what the EasyRMM server itself logged. Only super administrators see it, since it
spans every organization. Look here when something in the console seems to do nothing. Who did what is a different
record, the **Audit log**.

## Reading it

The newest lines are first, each with its time, level, message and, for a web request, the method, path, status and
duration. **Show** under Details lists a line's other values.

* **Level**: everything, warnings and errors, or errors only.
* **Search** looks in the message, the path and the other values.
* **Hide routine web requests** is on at first: the line every request leaves when it is answered with a status
  below 400. With it on, warnings and errors stand out.
* **Request**: select a request id to see every line that request left, routine ones included.
* **From** and **To** limit the time.
* **Follow** brings new lines every few seconds while the page is visible, you are on the newest page and at its
  top.
* **Older lines** pages back.

Each web request's id is also sent to the browser in the `X-Request-Id` response header.

## What is kept

Lines are kept 14 days, and at most 1,000,000 of them. The level is the server's own (`EASYRMM_LOG_LEVEL`): lines
below it are not logged at all. Writing never slows the server: if the database cannot keep up or is away for long,
lines are dropped and the page says how many since the server started. `docker compose logs server` still has
everything the server wrote.

Passwords, tokens and the secret parts of links are removed from the copy shown here.

The lines are not needed to restore a server, so the documented database dump leaves them out
([Backup and restore](backup-restore.md)).

## Not shown here

The patching engine, MeshCentral, the keystore, the database and the other containers keep their own output
([ADR-0124](../architecture/adr/0124-the-server-log-in-the-console.md)).
