# feat/hyperv-access-adr: WP-A0, ADR and contract (step 4a of the Hyper-V access plan)

Base `origin/int/hyperv` (0ce27ea4). Plan: `HYPERV_ACCESS_PLAN.md` rev 2 and its section 17 (owner answers).

## What was built (for the changelog)

* **ADR-0104 "Reaching a Hyper-V virtual machine"**, Accepted, not built. Owner words and the three owner answers (Q-A1,
  Q-A4, Q-A0) are quoted; every other decision is marked decided in review. It says up front that an install needs a network
  path from the VM to the server, and lists what is out of reach. It amends ADR-0099 section 6 and 11 in its text (ADR-0099
  itself is untouched; the integrator folds the two lines in). Index row added to `docs/architecture/adr/README.md`.
* **ADR-0079 amendment (2026-12-06):** grant kinds `hyperv_console` and `hyperv_guest_rdp`, one adapter method, the
  "allowed for VM console" opt-in per saved credential, `purpose` and VM ID on the audit rows.
* **The contract, as code:** `internal/hvaccess/contract.json` is the one source; `gen.sh` (python3 -I plus gofmt) writes
  `contract_gen.go`, `web/.../hyperv/access/contract.gen.ts` and `.../access/refusals.ts`; `gen.sh --check` fails on drift.
  Hand-written beside it: `Secret` (bytes, `***`, zeroed), `ParsePCB` (the exact pre-connection parser, fail closed) and
  lookups. `docs/notes/hyperv-access-contract.md` explains it for the builders.
* **Shared lines:** the `hyperv.console` permission (`rbac.go`, `types.ts`, `docs/security/rbac.md`, the permission test:
  Site Admin, Org Admin and Super Admin yes, Technician and Read-Only no); the 27 new refusal codes in the web table and the
  Go table; coverage floors; `THIRD_PARTY_NOTICES.md` rows for guacd and guacamole-common-js (marked "not in a release yet");
  `docs/operations/hyperv-access.md` skeleton (every area says "Not yet written").

## Proven, and where

* Go tests (`internal/hvaccess`, 93.5 percent): refusal table shape and completeness against plan 10.1, close-code
  uniqueness, VM states, opcode allow-list, `Secret` (decode with escapes and surrogates, mask, zero, no secret field
  that is not `Secret`), the source's consistency (enums, no secret column, hashes only), 7 accepted and 25 refused PCB
  forms, and `FuzzParsePCB` (run 11 s locally, about one million executions, no failure).
* `server/internal/winmod/hyperv`: the existing refusal test now accepts the contract's codes; a new test checks each is in
  `access/refusals.ts` only, with the contract's sentence, and the reused codes are in one table.
* `go vet` (linux and `GOOS=windows`), `gofmt`, `shellcheck` on `check-coverage.sh`; `gen.sh --check`; `tsc --noEmit`;
  vitest for `modules/hyperv` (4 files, 43 tests, 4 are the new `access.test.ts`); `check-md-links.py` (0 broken).
* Nothing was run on a real host: this package has no real-host proofs (plan 12).

## Decided in review

* **The Go contract package is `internal/hvaccess`** (root `internal/`), because the agent cannot import `server/internal/...`.
* **Pending floors apply when the folder exists.** The repo had no precedent (a floor for a missing package fails with "no
  coverage data"; elsewhere a package simply gets no floor until it has tests). So `check-coverage.sh` has a `pending` list
  that adds each floor once its folder exists, so the later packages never edit the script. `httpapi/hypervapi` is **not**
  raised to 80: its floor is 15 (measured 16.7 percent) and raising it would fail CI; its handlers' own tests raise it.
  `server/internal/hyperv` stays 70; the plan's 85 is applied to its `relay` and `agentinstall` sub-packages.
* **The refusal test treats contract codes as printed by the relay.** They have no script that prints them.
* **`Secret.MarshalJSON` writes `"***"`**, never the value, so an accidental log or result cannot leak it; the sealed
  parameter is built from `Reveal()`.
* **Close codes** 4001 to 4018 are mine (the plan listed reasons, not numbers).
* **`vm_not_running` covers `Starting`, `Stopping`, `Saving`, `Resuming`, `Reset`** as well as Off, Saved and Paused until S-A1
  shows which states 2179 admits.
* **`ParsePCB` is in the contract package as the reference.** A3 may move it into `agent/hvrelay` with its tests; the
  vectors go with it. The range check on `cbSize` follows the plan (16 to 256) while the
  parser requires `18 + 2*cchPCB`, the layout's real minimum; both are written in the contract.
* `installOpenStates` (the unique index's condition), the table columns and the job fields are the plan's rev 2 text turned
  into fields; where the plan was silent (for example `console_info`'s result) I chose names, and A2, A3 and A6 may add fields
  to `contract.json`.

## Not done

* No migration files, no routes, no relay, no guacd, no viewer: those are A1 to A7. The ADR status stays "Accepted, not
  built"; "Proven on" is empty.
* `docs/operations/hyperv-access.md` is a skeleton on purpose.
* ADR-0099 was not edited (rule: only WP0 touches it; the integrator folds in the §6/§11 amendment).
* The `guacd` image digest and the `guacamole-common-js` version are not chosen (A1 and A4; A1 must verify `vmconnect` and
  `preconnection-blob` support before it picks the digest).
* The web `Permission` type is edited only to add `hyperv.console`; no UI uses it yet.
