# feat/rdgw-adr (G0: ADR and contract for the Remote Desktop gateway)

## What changed (for the changelog)
* ADR-0107 (proposed): opening a remote desktop in the operator's own Remote Desktop app through a gateway on the server.
  Amends ADR-0104 (decision 5 replaced) and ADR-0026. Index entry added.
* `internal/hvaccess/contract.json` gains a `native` section (gateway wire values, limits, device RDP actions, denials,
  audit names, file values), the `device_rdp` kind (enum `sessionKind`), the `front` enum, the new relay-table columns,
  five refusals and five close reasons. `gen.sh` writes a new `native.gen.ts` next to the existing outputs.
* Golden `internal/hvaccess/testdata/relay_open_device_rdp.json` and tests (`native_test.go`).
* `server/migrations/00210_rdp_gateway.sql` (integrator renumbers).
* `modules.Remote` ("remote"): a non-role module with no toggle, the jobs no-module form for `remote.rdp_relay_*`.
* Coverage floors `server/internal/rdgw` 90 and `server/internal/httpapi/rdgwapi` 80 (pending until the folders exist).
* `docs/operations/remote-desktop-app.md`.
* Merged `origin/feat/rdgw-spike` (the spike note and the mstsc captures).

## Proven where
* Contract: `go test ./internal/hvaccess` (incl. `gen.sh --check`). Migration: applied up and down on a throwaway PostgreSQL 18
  and the relay's integration suite run against it (see the report).
* Nothing proven on a real computer by this package; the spike's findings are cited from its note.

## Not done
* No gateway, relay, agent, route, file builder or web code: G3, G2, G5, G4a, G4b, G6.
* The `E_PROXY` values came from rdpgw's source; G3 checks them against the spec text.

## Departures from the plan
* Columns `gateway_expires_at` and `agent_issued_at` (not `..._token_...`): the relay's column test rejects "token" in a
  column name unless it ends in `_hash`.
* No RSA signing certificate (ECDSA accepted); one name (Gate H GO); the file's signed scope must include PCB.
* The migration is in G0, not G2, because the contract's table list and the relay's column test need it together.
