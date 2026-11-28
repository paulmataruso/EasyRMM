# ADR-0061 slices 2 to 4: what was built, what was not

Based on `integration/2026-11`, after slice 1 (`6aafaa5a`). Migration `90722`
(the integrator renumbers it).

## Built

**Slice 3, MeshAgent follows MeshCentral's name.**
`meshAgent.server` in the heartbeat answer (`wss://<name>:<port>/agent.ashx`, from
`EASYRMM_MESH_PUBLIC_URL`, only for a device with remote access;
`agents.Service.SetMeshServer`). The agent acts only when the field is present
and differs from the `MeshServer` line of the installed `meshagent.msh`: it fetches the
settings through the signed download it already uses, requires that they name the
address and carry the installed `ServerID`, replaces only the `MeshServer` line,
restarts MeshAgent, at most once in 10 minutes, and refuses (reports in `status`)
when a `meshagent.mshx` lies beside it (`agent/meshagent/follow.go`,
`Runner.followMeshServer`). `certUrl` needed no change: MeshCentral reads it from
the loopback listener on every mode that terminates TLS, so its port does not
depend on the console's.

**Slice 4, the move of agents (core).**
* `internal/agentproto/moveinstr.go`: `move` in the heartbeat answer, signed with
  the job key under `EASYRMM-MOVE-SIG-V1` over `{v, id, deviceId, agent, from, to,
  nonce, issuedAt}`; `VerifyMove` refuses another device, another nonce (the
  heartbeat request's own, now returned by `client.Heartbeat` as `Nonce`), a `from`
  that is not the agent's server, a non-`https` target, an `issuedAt` not later than
  the last move, unknown fields, and an untrusted key. Capability `move.easyrmm`.
* Agent (`agent/move/follow.go`): `Follower` verifies, runs slice 1's address check
  and switch (`Mover.MoveAt`, recording the instruction's time as when it left),
  restarts, reports on `/move` (kind `instruction`), and waits an hour before
  trying the same instruction again. Wired in `main.go`, announced from the runner.
* Migration `90722_name_moves.sql`, `server/internal/namemoves`: one row per move,
  `Start` and `Back` under an advisory lock that first looks at the updater's `hold`
  file, generation = max(time in ms, last+1), audit records `names.move_started` and
  `names.move_back`; the new console name must be one this server serves agents on
  (a configured origin or a trusted added name; `/address` confirms the added name
  too, `agentapi.WithServedNames`). Primary = target of the last move not moved back;
  `Target` offers a move to every address that was part of a move.
* `agentapi`: the heartbeat carries the instruction to a device that announced the
  capability and reached the server on an old address (`WithMoves`).
* API (`namemoveapi`, `settings.manage`, step-up on writes): `GET
  /api/v1/settings/names`, `POST .../move {console, mesh}`, `POST .../move-back`.

Tests: unit (`agentproto`, `agent/move`, `agent/meshagent`, `agent/runner`,
`agents`, `namemoves`) and integration (`namemoves`; `agentapi`: the real handler,
ring and database, the instruction verified with the agent's `VerifyMove`, replay,
capability, move back). Coverage floor added for `namemoves`.

## Not built

* **Slice 2, the EasyPatch agent's `set-server`.** It is C# (three platform CLIs under
  `easypatch/agent`) and this machine has no .NET SDK, so nothing could be built or
  verified. The `agent: "easypatch"` instruction, `move.easypatch` and
  EasyRMM's agent running `set-server` after its own move wait for it.
* From slice 4: the primary pair read by install commands, email links, the
  authenticator issuer, EasyPatch instructions and link matching; the initial pair
  from the slice 1 record (until a move, `.env`'s pair is the primary, the ADR's
  fallback for a start with no record); the step 1 gate (every device able to move,
  **Start anyway**, **Update these agents**, trust checks from ADR-0055 5b1, step-up
  refusal of keys); `.env` offered per server, the banner, `names move --to-env`,
  **Forget**, the shared-ID alert, `setup.sh --upgrade`'s warning, `upgradeFrom`;
  the precedence over ADR-0055; the alert for a confirmation that does not verify;
  the web console page and devices column; `name_moves` on `NOTIFY` (a four-second
  cache stands in); the move generation read by the updater's rollback guard.
* Slice 5 (MeshCentral's move, step 2) and later.

## CHANGELOG

```
- **Agents follow a move of the deployment to a new name**
  ([ADR-0061](docs/architecture/adr/0061-moving-to-a-new-name.md), slices 3 and 4).
  A super administrator can move agents to another name this server serves
  (`POST /api/v1/settings/names/move`, and back): each agent on an old address is
  sent a move signed with the job key, bound to its own heartbeat, and switches only
  after the new address confirms itself with a signature by a key the agent
  trusts. MeshAgent follows MeshCentral's address when it changes. Migration 90722.
```
