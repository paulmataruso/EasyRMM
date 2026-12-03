# feat-quickassist-rest notes

Changelog:

- Added: a Quick Assist session's MeshAgent node must carry the session's Tag; a node that claims a session it does not belong to is refused and audited (`quickassist.session.node_refused`), and never removed.
- Added: when a session's MeshAgent disconnects or reconnects, the console is told at once over the Quick Assist stream and the session row says "Remote tools disconnected".
- Added: the 9-character link code. The link page shows it; a program with no ticket asks for the server address and the code, and after the user's yes trades them for the ticket (`POST /qa/code`). The page also offers the program without a ticket (`GET /qa/<token>/program`).
- Added: Linux shell fetcher, `curl -fsSL <server>/qa/<token>/run.sh | sh`, shown on the link page.
- Added: the runner warns its user five minutes before the session ends by its idle or length limit (the status answer carries `endsInSeconds` and `endsFor`).
- Added: the Quick Assist Active list and a running session's details say that a session cannot click UAC prompts or the lock screen.
- Removed: the unused `quick_assist_orgs` table.

Implementation status: ADR-0080 amended (2026-12-03, two sections). The earlier "not built yet" list was partly stale: the stale-link revoker, the settings in Settings > General, the idle limit and the one-time extension (with its console button) were already built by `ws/qa-limits`. This slice built the rest, checked those, and corrected the ADR.

Migrations: `92401_quick_assist_link_code.sql` (adds `quick_assist_links.code_hash`, unique where set), `92402_drop_quick_assist_orgs.sql`. The integrator renumbers.

Decisions in review (not the owner's):

- The link code is a key to the server's ticket, not the ticket in base32: nine characters cannot hold a signature. It is derived from the link token, so only its hash is stored; links made before the migration have no code and show none.
- The per-organization MeshCentral group is the Quick Assist site's group, which the remote service already creates, names "Organization / Quick Assist", gives rights and removes with the site. A second group mechanism was not built; the empty-group deletion in the first design was not built either.
- The idle limit stays the server's timer; the runner only warns (it cannot see remote sessions or jobs).

Proven (Go integration tests against PostgreSQL, `server/internal/quickassist`): code derivation and typing forms; the code trades for a ticket that enrolls, uses a one-time link up, spends a permanent link's bucket, is limited per address, and every refusal is alike; the page shows the code and the commands; the program without a ticket uses nothing up; the real runner built from this tree, given the address and the code, asks consent first and runs a whole session to a verified cleanup; the real `run.sh` served by the real routes, run with its terminal swapped for a file, downloads, runs, ends and deletes the download; shellcheck and `sh -n` pass on the plain, https and pinned forms (`quickassistapi/run_test.go`); the status answer's countdown. Runner unit tests for the typed address and code and the warning text. Web unit tests for the UAC note. `GOOS=windows go vet ./agent/...` passes.

Not proven: nothing was run on Windows (the link-code prompt there reads the console; a double-clicked program has one, but it was not tried); the pinned form of `run.sh` was rendered and checked, not run against a server on its own certificate authority; a real MeshCentral returning `agent.tag` (see the earlier note: the Tag check is strict).

Not done: the page still cannot show the SHA-256 of the file the user downloads (the trailer differs per download; the header `X-Program-Sha256` has the program's). `run.sh` is x86-64 only because the server builds the Quick Assist runner for amd64 only.
