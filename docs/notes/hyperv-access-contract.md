# Hyper-V access: the shared contract

Read by the builders of the access packages (plan `HYPERV_ACCESS_PLAN.md` rev 2, section 12) who work in parallel and
never see each other's code: A1 guacd, A2 server relay, A3 agent relay, A4 viewer, A5 console and guest RDP, A6 install
(Windows), A7 install (Linux). ADR-0104 is the decision; this is the interface.

**The contract is code, not prose.** `internal/hvaccess/contract.json` is the one source. `internal/hvaccess/gen.sh` writes:

| File | For |
|---|---|
| `internal/hvaccess/contract_gen.go` (package `hvaccess`) | Go: server, agent, tests |
| `web/src/pages/devices/modules/hyperv/access/contract.gen.ts` | the viewer and the dialogs |
| `web/src/pages/devices/modules/hyperv/access/refusals.ts` | `ACCESS_REFUSALS`, joined into `HYPERV_REFUSALS` |

`internal/hvaccess/gen.sh --check` fails when a copy is stale; run it before you push, and CI runs it. **Never edit a
generated file.** If the contract is wrong or too thin, change `contract.json` on `int/hyperv` in a small commit, run
`gen.sh`, and tell the other builders. Do not diverge silently. The hand-written parts beside it are `Secret`
(`secret.go`), `ParsePCB` (`pcb.go`) and the lookups (`access.go`).

**Why the types exist before their users.** Every type is read by a test now (`contract_test.go`, the Hyper-V module's
refusal test, `access.test.ts`); the relay, agent and install packages import them later and keep no copy. Nothing is
parked: a type no package or test uses is removed by the integrator.

## 1. The two streams

**Browser stream** (A2 serves, A4 uses): `GET /api/v1/hyperv/relay/{sessionId}/stream`, WebSocket, subprotocol
`easyrmm-guac` (`SubprotocolBrowser`). Text messages are Guacamole instructions. The server passes **only** the opcodes in
`BrowserOpcodes` (`key mouse size ack sync nop disconnect`) from the browser; `BrowserClipboardOpcodes` (`clipboard blob
end`) only for a `guest_rdp` session whose organization allows the clipboard. Anything else closes the session with
`protocol_violation`. The ticket is a query value, single use, 30 seconds, stored hashed, and **never logged**.

**Agent stream** (A2 serves, A3 dials): `wss://<server>/api/agent/v1/hyperv/relay/{sessionId}`, subprotocol
`easyrmm-hvrelay.v1` (`SubprotocolAgent`), the one-time token in the header `X-Easyrmm-Relay-Token`
(`AgentTokenHeader`), never in the URL. **Binary** messages are the target's TCP bytes, unchanged, both ways. **Text**
messages are one `ControlFrame` `{t, reason?}`:

| `t` | From | Meaning |
|---|---|---|
| `ready` | agent | The target is verified and connected; bytes may flow. |
| `ping` | server | Every 30 seconds. An agent that sees none for 30 seconds closes the relay. |
| `pong` | agent | The answer. |
| `close` | either | The sender ends the relay; `reason` is a close reason or a refusal code. |

Capability: `native.hyperv_relay.v1` (`CapabilityRelay`); an older agent gives `agent_too_old`.

## 2. Close reasons and WebSocket close codes

The row's `close_reason` is the reason; the viewer sees the code and shows the sentence. Standard 1000 and 1001 and
application codes 4001 to 4019, each used once.

| Reason | Code | Reason | Code |
|---|---|---|---|
| `browser_closed` | 1000 | `agent_lost` | 4010 |
| `server_stopping` | 1001 | `agent_stream_closed` | 4011 |
| `operator_ended` | 4001 | `setup_timeout` | 4012 |
| `idle` | 4002 | `replaced` | 4013 |
| `hard_timeout` | 4003 | `slow_viewer` | 4014 |
| `manage_ended` | 4004 | `protocol_violation` | 4015 |
| `session_revoked` | 4005 | `target_changed` | 4016 |
| `user_disabled` | 4006 | `pcb_mismatch` | 4017 |
| `server_restarted` | 4007 | `not_rdp` | 4018 |
| `device_moved` | 4019 | | |
| `vm_stopped` | 4008 | `vm_moved` | 4009 |

`replaced`: a second open from the **same web session** closes the first viewer and reattaches. A second open from
another web session or user creates its own session (or, if S-A1 shows 2179 admits one console at a time, is refused
with the other operator's name).

## 3. Accepted VM states

A console or guest RDP session is offered for `Running`, `RunningCritical` and `Paused` (the spike: a paused VM shows its frozen screen) and **not** for a shielded VM (`shielded_vm`
in any state). `Off`, `Saved`, `Starting`, `Stopping`, `Saving`, `Resuming` and `Reset` give `vm_not_running`
(with Start beside it). `hvaccess.VMStateOK` and `VMStateRefusal` are the one check. S-A1 may narrow the list (which
states 2179 admits, and the one-console rule); when it does, `contract.json` changes first.

## 4. The pre-connection PDU (`ParsePCB`)

The relay accepts **exactly one** PDU at the start of the viewer's bytes, then passes bytes through without interpreting a
later PCB-shaped PDU. The accepted forms, from [MS-RDPEPCB] version 2:

```
cbSize u32 LE | flags u32 LE | version u32 LE | id u32 LE | cchPCB u16 LE | wszPCB (UTF-16LE, cchPCB units)
```

* `cbSize` 16 to 256 and exactly `18 + 2 * cchPCB`; a PDU that is not complete yet is `ErrPCBShort` (read more).
* `flags` 0; `version` 2 (version 1 is refused); `id` any.
* `cchPCB` 1 to 64; the string ends in one NUL or in two (guacd's FreeRDP sends two and counts both, found by WP-A5's run against the real guacd; VMMS accepts it) and has none inside; every unit is ASCII.
* The string is the authorised VM ID: GUID text of 36 characters, **braces optional** (a pair or none), **case-insensitive**,
  nothing after it. No-hyphen and `urn:uuid:` forms are refused.
* **Only if the enhanced option is built** (`enhancedBuilt`): the ID may be followed by exactly `;EnhancedMode=1`.
* Everything else is `ErrPCBMalformed` or `ErrPCBMismatch`; the relay closes with `pcb_mismatch`. The error text is never sent
  to the viewer.

`ParsePCB` is the reference. A3 uses it (or moves it into `agent/hvrelay` with its tests and fuzz target; the vectors in
`contract_test.go` go with it). `FuzzParsePCB` is in `contract_test.go`; the guac parser has its own.

## 5. Jobs

Parameters and results are the Go structs `<Action>Params` and `<Action>Result` and the TypeScript interfaces of the same
names. **A field of type `Secret` is a sealed job parameter** (Go: `hvaccess.Secret`, bytes; TypeScript: string, typed once
in the browser and never kept). `Secret` marshals as `"***"`; build the sealed parameter from `Reveal()`, and `Zero()` it
after use.

| Action | Kind | Wait | Result |
|---|---|---|---|
| `console_info` | winmod read | 15 s | listener, firewall allow for 2179, enhanced setting, addresses, state |
| `relay_open` | **native** (`agent/hvrelay`), Quick | 15 s | `{ok, code?, address?}`; the relay outlives the job |
| `relay_close` | **native**, Quick | 15 s | `{ok}` |
| `vm_agent_probe` | winmod read | 30 s | untrusted guest text, L2-verified addresses, SSH banner and key |
| `vm_agent_preflight` | runner step (credentials) | 1 min | `{ok, step?, code?, address?}` |
| `vm_agent_install_start` | winmod, runner sequence `agent_install` | 2 min | `{opId, installId}` in seconds |
| `vm_agent_install_ssh_start` | **native** (`agent/hvssh`), operation `agent_install` | 2 min | `{opId, installId}` |
| `vm_agent_install_status` | winmod read | 30 s | progress from the guest's key-value data |
| `vm_agent_install_cleanup` | winmod | 2 min | `{ok}` |

Tiers, permissions and timeouts are the plan's section 10.1 table; the constants for the action names and the native flag
are `Action…` and `NativeActions`. The `agent_install` journal kind's schema entry is A6's hunk in the operations package.

## 6. Tables

`hyperv_relay_sessions` (migration `97100_`, A2) and `hyperv_agent_installs` (`97200_`, A6). The row types are
`HypervRelaySessionsRow` and `HypervAgentInstallsRow`; the column lists are `ColumnsHypervRelaySessions` and
`ColumnsHypervAgentInstalls`, in order. Both have row-level security by organization; closed rows are purged after 90 days.

* Hashes only: `ticket_hash` and `agent_token_hash` are hashes of 256-bit values. No password, key or token is a column
  (a test fails on a column named like one). `detail` of an install holds only `InstallDetailKeys`.
* `hyperv_agent_installs` has a **partial unique index on `(organization_id, vm_id)` where `state` is in
  `InstallOpenStates`**; `InstallStateOpen` is the one test of it.
* States: relay `pending open closed`; install `pending preflight starting installing enrolled
  enrolled_waiting_approval enrolled_unverified done failed canceled`. Link evidence: `install_token_unconfirmed`, then
  `install_token_confirmed` when the enrolling device's BIOS serial or MAC set matches the VM's.
* The `97` prefix was checked against the plans' batches (98100, 98300, 98600) on 2026-12-06; the integrator renumbers.

## 7. Limits

`Limit…` constants (Go) and `LIMITS` (TypeScript): 6 relays per host (the agent caps at 8); 3, 25 and 200 open sessions per
operator, organization and server; 30 seconds from the open to the agent being ready (was 20; see the timing note of feat-hyperv-vmconnect), a 45-second agent token; idle 30 minutes (setting 1 to 240); hard maximum 8 hours
(setting 1 to 24) with a banner 2 minutes before; credentials in memory at most 20 seconds; 16 MiB/s each way and a 1 MiB
viewer queue; 4,000 characters of typed clipboard text. The 45-second `pending` reaper and the 2-minute install-token
reaper are `LimitPendingReapSeconds` and `LimitInstallPendingReapSeconds`.

## 8. Refusal codes

`hvaccess.RefusalCodes` and `Refusals` (Go), `ACCESS_REFUSALS` (TypeScript, joined into `HYPERV_REFUSALS`). The module's
refusal test now takes these codes as printed by the server and the agent rather than by a PowerShell script, and checks
that the console's sentence is the contract's. **Codes the module already has and this feature reuses** (not added again):
`shielded_vm`, `vm_busy`, `already_installed`. New: `agent_too_old`, `vm_not_running`, `host_auth_failed`,
`target_not_vm_address`, `address_unknown`, `no_host_path`, `target_changed`, `not_rdp`, `pcb_mismatch`, `relay_limit`,
`setup_timeout`, `agent_lost`, `guest_no_dns`, `guest_no_route`, `guest_tls_refused`, `guest_proxy_required`,
`guest_auth_failed`, `guest_service_missing`, `guest_not_ready`, `guest_not_supported`, `host_key_changed`,
`already_running`, `guest_stopped`, `enrollment_failed`, `enrolled_unverified`, `no_sudo`, `no_curl`. A package that needs
another code adds it to `contract.json`.

## 9. Audit, grants, permission

Audit actions (`Audit…` constants): `hyperv.console_open`, `.console_close`, `.console_rdp_file`, `.console_denied`,
`.guest_rdp_open`, `.guest_rdp_close`, `.guest_rdp_denied`, `.session_end`, `.agent_install_start`, `.agent_install_enrolled`,
`.agent_install_done`, `.agent_install_failed`, `.agent_install_cancel`, `.agent_install_cleanup`. Grant kinds for
`rdpcreds`: `hyperv_console`, `hyperv_guest_rdp` (ADR-0079, amended). Permission `hyperv.console` (`rbac.PermHyperVConsole`,
already added): Site Administrator and up, **Technician off**.

## Shared lines this work package pre-added (nobody else edits them)

* `scripts/ci/check-coverage.sh`: the floor for `internal/hvaccess`, and a `pending` list that applies each later package's
  floor (`winmod/hyperv/access` 85, `winmod/hyperv/install` 85, `server/internal/hyperv/relay` 85, `agentinstall` 85,
  `agent/hvrelay` 85, `agent/hvssh` 85, `internal/guacproto` 90) from the day its folder exists. `httpapi/hypervapi` stays 15.
* `web/.../hyperv/refusals.ts`: one line joining `ACCESS_REFUSALS`.
* `hyperv.console` in `rbac.go`, `web/src/api/types.ts`, `docs/security/rbac.md` and the permission test.
* `docs/operations/hyperv-access.md` has one owner (A0); the other packages write notes, and the integrator folds them in.
