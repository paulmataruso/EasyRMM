# feat-quickassist-rest notes

Changelog: Added: a Quick Assist session's MeshAgent node must carry the session's Tag; a node that claims a session it does not belong to is refused and audited (`quickassist.session.node_refused`), and never removed. Added: when a session's MeshAgent disconnects or reconnects, the console is told at once over the Quick Assist stream and the session row says "Remote tools disconnected".

Implementation status: ADR-0080 amended (2026-12-03). The EasyPatch token and runner child were already built on main (QA6); this slice checked that every end path (end, decline, lost, sweep) revokes the token and the endpoint, and corrected the ADR text, which still listed them as not built.

Migration: none.

Proven (Go integration tests against PostgreSQL, `server/internal/quickassist/quickassist_mesh_integration_test.go`, with a fake MeshCentral node list driving the real remote sync): foreign Tag refused at report time with audit; no Tag refused; own Tag (any case) accepted; a node that appears later with a foreign Tag is unlinked and audited; connect and disconnect each push one `mesh` event, an unchanged sync pushes none, the row's `meshDisconnected` follows; a never-connected node is not shown as disconnected. Web unit test for the row text. `GOOS=windows go vet ./agent/...` passes (no agent code changed). The existing EasyPatch integration tests still pass.

Not proven: a real MeshCentral returning `agent.tag` in its node list (the check is strict, so a MeshCentral that omits it would refuse every node; read it in the first real session). Nothing run on Windows.

Not done (other items in the ADR's "Not built yet" list, outside this slice): 9-character link code, stale-link revoker, settings for caps and timings, idle limit, length extension, per-organization group, Linux shell fetcher.
