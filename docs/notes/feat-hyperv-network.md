# feat/hyperv-network: virtual switches and a VM's adapters (WP-N, Hyper-V wave 1)

Branch `feat/hyperv-network` from `int/hyperv-w1` (d448f9ac). Migration prefix 98500: **none used** (no migration needed). No ADR number
taken: the amendment is under `### WP-N` in ADR-0099's "Amended 2026-12-13: wave 1 as built". Operator documentation: `docs/operations/hyper-v.md`,
"Switches".

## What is built

Seven actions, all single calls found by ID (no operation, runner or `opId`), package `server/internal/winmod/hyperv/network/`:

| Action | Tier / permission | What it does |
|---|---|---|
| `switch_list` | read, view (30 s fresh) | switches (id, name, type, bound adapter, vmCount, notes, SET flag), physical adapters, cluster-node flag |
| `switch_create` | 1, manage | Internal or Private switch, notes; `exists`; warns on a cluster node |
| `switch_set` | 2, manage (switch name typed) | rename, notes, Internal to Private and back; refuses every change of an External switch |
| `switch_remove` | 3, destroy (name typed, step-up) | Internal or Private only; `switch_in_use`, `external_switch`, `clustered_host` |
| `vm_nic_add` | 2, manage (VM name typed) | `Add-VMNetworkAdapter`, then `Connect-VMNetworkAdapter -VMSwitch <object>`; a refused connect removes the new adapter |
| `vm_nic_remove` | 2, manage | adapter by ID |
| `vm_nic_set` | 2, manage | connect or disconnect, access VLAN or untagged, dynamic or static MAC, MAC spoofing, DHCP guard, router guard |

Web (`web/src/pages/devices/modules/hyperv/network/`): the **Switches** section (list, physical adapters, create, change, remove with the VM
count, right-click menu, External rows read-only with the reason), `nicActions()` (the one list of Add, Change and Remove), the VM **Network**
card (in `SETTINGS_CARDS`), the VM menu entry "Add network adapter", `switches.ts` (`useSwitches`, `HvSwitch`, types corrected to the Go types),
`useNetworkChange` (a refusal comes back as the refusal table's sentence), `refusals.ts` (six new codes).

## Departures (see the ADR sub-section)

* No external switch support, as the brief says. `switch_set` refuses every change of an External switch, not only a type change.
* Cluster node = the Cluster service runs (`status` also reads the registry).
* Adapter guards are not in `vm_get`: the change dialog is tri-state ("Leave as it is / On / Off").
* `switch_list` has no `serverHost`; the ADR draft's text for it is WP-X's.
* **One test outside this package had to change and could not be changed here**: `web/.../hyperv/access/vmaccess.test.tsx` asserts that
  `VM_ACTIONS.map(key).slice(-6)` is the six access lines. Any wave-1 package that adds a VM menu entry (this one adds `nic_add`) breaks it,
  because the areas are spread after them. The fix is one line: compare the access keys in order after filtering the registry to them
  (`VM_ACTIONS.map(k).filter((k) => mine.includes(k))`). The edit was refused in this session (outside the package's folders), so the web
  vitest run of this branch is red on that one test; the integrator fixes it once for all packages.
* The Windows runner cases run the switch and adapter scripts against real Hyper-V; the stand-ins cover only an External switch, a cluster
  node (a `Get-Service` function the case defines), a clustered VM and a running Generation 1 VM.

## Gates (from the builder's machine)

Go: `go test ./server/internal/winmod/...` green; coverage of `winmod/hyperv/network` **100.0%** (floor 85); `gen.sh --check` (a Go test) green;
`GOOS=windows go vet ./agent/... ./server/internal/winmod/hyperv/...` clean; `go vet -tags integration ./server/internal/jobs/` clean;
`golangci-lint` clean for the package and the new integration test (the only findings are other packages' skeletons and a lifecycle import
ordering, not this branch's). Integration (`TestWinmodHyperVNetwork*`, real PostgreSQL 18): tiers and typed confirmations, 403 for a Technician,
step-up on a removal, the clustered guard, the audit rows with `old` and `new`, the drops, strict results; green. Web: `tsc --noEmit` clean; vitest
of `hyperv/network` 23 tests green (the whole `hyperv` folder: all green except the access test above).

## Proof sheet (real machine, after the release; nothing was run on a machine)

Host: a Hyper-V host with at least one Generation 2 and one Generation 1 VM; the test host's existing External switch if there is one.
The proof runner fills **Seen**.

| # | Steps | Expected | Seen |
|---|---|---|---|
| P-N1a | Switches > Create switch: private "pn-private", notes "proof" | row appears; `Get-VMSwitch` shows Private and the notes; no confirmation asked | |
| P-N1b | Create internal "pn-internal" | row appears; the host has a `vEthernet (pn-internal)` adapter | |
| P-N1c | Create "PN-PRIVATE" (another case) | refused: "Something with that name already exists" | |
| P-N1d | Create a name with `*` and with `[x]` | the button stays disabled with the sentence; by API: 422 | |
| P-N1e | Change pn-private: rename to "pn-renamed", notes cleared (name typed) | row renamed; `Get-VMSwitch` agrees; audit row has `old` and `new` | |
| P-N1f | Change pn-internal to private, then back to internal | type flips both ways; the host adapter goes and comes back | |
| P-N1g | Remove "pn-renamed" (name typed, step-up) | gone from the list and from Hyper-V | |
| P-N1h | Connect a VM's adapter to pn-internal, then try Remove pn-internal | dialog says "1 virtual machine has an adapter"; by API: `switch_in_use`; nothing removed | |
| P-N1i | Disconnect that adapter, then Remove pn-internal | removed | |
| P-N1j | Open Change or Remove on an External switch | no menu; the sentence says External switches come in the next release; by API: `external_type_change` and `external_switch`. **If the host has no External switch this row is not run: the stand-in cases cover it (flag it).** | |
| P-W1 | On a running Gen 2 VM: Add network adapter (switch pn-internal, name "Backup") | adapter appears without a restart; MAC dynamic | |
| P-W1b | Same VM, running: Change > access VLAN 20, then untagged | VLAN shown in the Network card each time; `Get-VMNetworkAdapterVlan` agrees; the guest stays running | |
| P-W1c | Same VM, running: DHCP guard On then Off; Disconnect then connect | flags and connection follow; guest stays running | |
| P-W2 | Same VM, running: Change > MAC address Static `00:15:5D:AA:BB:01` | the option is disabled with "Turn the VM off to change this"; by API: `vm_must_be_off` | |
| P-W2b | Turn the VM off; Change > Static MAC, then Dynamic | address set, then dynamic; audit shows both values | |
| P-W2c | Remove the adapter (running Gen 2) | gone; guest stays running | |
| P-W2d | A Generation 1 VM that runs: Add network adapter | disabled: "Turn the VM off to change this"; by API: `vm_must_be_off` | |
| P-W2e | Same Gen 1 VM, off: Add, Change, Remove | all work | |
| P-N4 | A clustered VM's menu | no "Add network adapter" | |

Unproven: Windows Server 2016 to 2022, Server Core, a real cluster node (only the stand-in), a switch on a Switch Embedded Teaming host
(listed only), 8 adapters (the limit is Hyper-V's own message).
