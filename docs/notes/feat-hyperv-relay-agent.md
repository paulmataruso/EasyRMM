# feat/hyperv-relay-agent: WP-A3, the agent relay (Hyper-V access, step 4b)

Branch `feat/hyperv-relay-agent`, from `origin/main` (rc.25, 23b77127) with `origin/feat/hyperv-access-adr` and
`origin/feat/hyperv-access-spike` merged. Plan: `HYPERV_ACCESS_PLAN.md` rev 2, sections 5.2, 6.2, 10.1 and 12 (row WP-A3).
The merge of the ADR branch conflicted in two shared lists (`docs/architecture/adr/README.md` and
`scripts/ci/check-coverage.sh`); both were resolved by keeping both sides.

## What is built

**`agent/hvrelay/` (new, the security-critical part).**

* `target.go`: the proof. `AuthorizeGuest` (rules 1, 2, 4, 5, 6), `Recheck` (rule 3), `CheckConsole`, `ParseGuestAddress`, and
  the `HostView` the tests replace.
* `relay.go`: `Manager` (`Open`, `Close`, the two native handlers `hyperv.relay_open` and `hyperv.relay_close`), the copy
  loops, caps, rate limit, watchdog, one-PCB rule, TPKT guards, recover in every goroutine.
* `dial.go`: the one dial in the package, of a literal `netip.AddrPort`, bound to the host's own address on the proof's
  interface; a socket control hook checks the address the OS is about to connect to is the proven one.
* `host_windows.go`, `host_script.go`, `parse.go`: the Windows host view. One fixed read-only PowerShell script (run with
  `-EncodedCommand`, Hyper-V's CIM `Msvm_ComputerSystem` and the Hyper-V cmdlets for the VM's adapters and switches,
  .NET for the host's interfaces, `Get-NetNeighbor`) returns one JSON object; `GetIpNetTable2` reads the neighbour table
  for the re-check; `SendARP` is the one best-effort nudge.
  `host_other.go` refuses everything off Windows.

**Wiring.**

* `agent/client/hvrelay.go`: `HVRelayStream` (signed upgrade, subprotocol `easyrmm-hvrelay.v1`, the one-time token in the
  header `X-Easyrmm-Relay-Token`, never in the URL) and `ServerHost`; `channel.go` got `dialSignedHeader` (a small refactor).
* `agent/cmd/easyrmm-agent/hvrelay.go` and a 4-line hunk in `main.go`: the WebSocket adapter, the server's addresses for the
  denial list (a name is resolved here, in the agent's own code, never in `hvrelay`), and the natives, on Windows only.
* `agent/jobs/exec_windows.go`: the capability `native.hyperv_relay.v1` is in the Windows agent's `Accepts`.

**`server/internal/winmod/hyperv/access/` (new).** `console_info` (script, pinned) and the catalog entries of the two native
actions (`relay_open`, `relay_close`, Quick, permission `hyperv.console`). One line in `winmod/hyperv/hyperv.go`.
**A2 must not register these three again** (a second `NewCatalog` entry with the same name fails the build).

## The rules, and where each is tested

| Plan 5.2 / 6.2 | Code | Test |
|---|---|---|
| 1 VM exists, Running (or RunningCritical), not shielded | `vmChecks` | `TestVMStateAndSwitch` |
| 2 L2 proof: neighbour entry on an interface on the VM's switch, MAC equal to the VM's adapter MAC; private switch gives `no_host_path` | `prove`, `candidates` | `TestGuestAddressProven`, `TestMACMismatchRefused`, `TestNeighborStates`, `TestVMStateAndSwitch` |
| 3 re-check after connect, before the first byte | `Recheck` (reads the neighbour table alone through `GetIpNetTable2`, no process) | `TestRecheck` (other address, mapped form, MAC changed, entry gone, unreachable, other interface, failed read), `TestChangedBetweenCheckAndConnect` |
| 4 denials | `ParseGuestAddress`, `AuthorizeGuest` | `TestForgedAndDeniedAddresses` (38 forms), `TestLinkLocalIPv6`, `TestServerAddressDenied`, `FuzzParseGuestAddress` |
| 5 no resolver; literal dial | `dial.go` | `TestNoResolverNoListener` (AST: no `net.Resolver`, `Lookup*`, `Dial*`, `Listen*`, `ParseIP`, one `DialContext`, no resolver field, banned imports), `TestDialLiteral` |
| 6 ports 3389 or typed; never 2179 | `ValidPort` | `TestPorts`, `TestValidation` |
| 7 protocol guard | `firstBytes`, `fromTarget` | `TestNotRDP`, `FuzzFirstBytes` |
| 8 caps, no UDP, one connection per session, no listener | `Open` | `TestCaps`, `TestCapRace`, AST test |
| 10 guest forging: host address, host-LAN address, 169.254.169.254, 168.63.129.16, `::ffff:127.0.0.1` | all of the above | `TestForgedAndDeniedAddresses`, `TestForgedTargetsNeverDial` (no dial to target or server, no slot used) |
| 6.2 console PCB exact, one PDU only | `hvaccess.ParsePCB` (kept in `internal/hvaccess`, as the contract note allows) | `TestConsolePCBRules` (15 bad forms), `TestOnePCBOnly`, `FuzzFirstBytes`, plus `FuzzParsePCB` of A0 |
| 6.2 limits: 8 relays, 64 KiB buffers, watchdog 30 s, setup 20 s, 16 MiB/s, 24 h backstop | `Config` defaults | `TestWatchdogAndLifetime`, `TestCaps` |
| 6.2 no payload in logs; recover logs a code only | `recovered` | `TestNoPayloadInLogs`, `TestLogCallsCarryNoPayload` (AST), `TestPanicRecovered` |
| the token | `Secret`, zeroed after the handler | `TestTokenZeroed`, `TestHandlers`, `TestRelayOpenParameters` (nothing in kept params or audit) |

The CIM stand-ins are built from the spike's real captures in `testdata/spike/fixtures/` (`helpers_test.go`): the VM's adapters
and the host's neighbour table are the captured ones. What the spike did not capture, the host's interface list, is written
from the same host's recorded facts (10.77.0.1/24 on the vNIC of EasyRMM-Test-Internal, 172.16.0.85 on the LAN).

## Found by the tests

* A panic in the stream-reader or target-reader goroutine would have taken the whole agent down (the `recover` was only in the
  parent goroutine). Every relay goroutine now recovers (`TestPanicRecovered`).

## Proven where

* **Tests on Linux** (`go test -race ./agent/hvrelay/`, 92% coverage; floor 85), fuzz runs of 20 s each on
  `FuzzFirstBytes` and `FuzzParseGuestAddress`, `GOOS=windows go vet ./agent/...`, `go mod tidy -diff`, the winmod tests.
* **Windows CI** on the branch: see the end of this file.
* **HV1, as SYSTEM** (`hv-win-a` restored to `clean`, started, then restored again and turned Off): see the end of this file.

## Decided in review

* `relay_open` and `relay_close` are catalogued as Changes, Quick, permission `hyperv.console`, no typed confirm: the server's
  session code is the confirmed and stepped-up operation; the agent proves the target again whatever the job says.
* The job's `streamUrl` is checked (path must be the relay's) but never dialled: the agent dials its own configured server,
  so a job cannot send the token to another host.
* The agent refuses any IPv4-mapped IPv6 address as written (it does not unmap and accept), and requires the target to be
  on-link on the proof's interface; it binds the dial to the host's own address there.
* A link-local IPv6 target needs its zone, which must be the interface index (or an alias without spaces).
* A refusal that needs no host read (a port, the address's form, a loopback or metadata address) is made before the host is read.
* An unknown VM state is "not running". An error reading the shield state counts as shielded.
* After a refused guest target the agent sends one ARP request (`SendARP`, no connection, no payload) only when the table has
  no usable entry and the address is on-link on the VM's switch, then reads the table again once.
* `console` accepts the enhanced suffix only when `Config.EnhancedBuilt` is set; the agent does not set it (S-A3 is a later
  checkbox).

## Not done, and why

* **Capability gating on the server.** The server's job code gates Quick jobs on `job.native.lane` only. `agent_too_old` for an
  agent without `native.hyperv_relay.v1` is A2's check (it reads the device's accepted capabilities); an old agent otherwise
  answers "no handler for that native action". I did not touch the shared winmod/jobs code.
* **Windows tests of `host_windows.go`** run only where Hyper-V is: the Windows CI runner has no Hyper-V, so the script is proven
  on HV1 only.
* No `FuzzParsePCB` in `hvrelay`: the parser stays in `internal/hvaccess` with its vectors and fuzz target (A0); `FuzzFirstBytes`
  fuzzes the relay's use of it.
* The relay's latency: the one PowerShell read takes 5 to 10 seconds as SYSTEM on HV1 (a nested VM; about 2 seconds as
  Administrator), so a guest or console open takes 7 to 9 seconds there. That fits the setup limit (20 s) and the job's 25 s,
  but not by much; a faster read (CIM only, no Hyper-V module) is a follow-up if a slower host shows it.
* The re-check does not read the VM's state or adapters again (only the neighbour table, as the plan's rule 3 says).

## Real check on HV1 (2026-12-06, as SYSTEM through a scheduled task, staging `C:\Windows\Temp\EasyRMM-a3relay-<random>`)

`hv-win-a` restored to `clean`, started, checked, restored to `clean` again and turned Off. The staging folder, the task and
the HTTP file served from the dev machine for the upload are gone; the firewall, switch and other guests were not touched.
The harness is a 150-line `main` that was not committed (it drives `hvrelay.NewManager` with the real `WindowsHost` and a
fake server stream); `agent/hvrelay` itself was run on the host as `hvrelay.test.exe` for the Windows-only tests.

* The real host view read the VM (Running, adapter 00:15:5D:00:55:05 on EasyRMM-Test-Internal), the vNIC
  `vEthernet (EasyRMM-Test-Internal)` (10.77.0.1/24), the LAN interface (172.16.0.85/24) and 104 neighbour entries;
  `GetIpNetTable2` found the same 10.77.0.11 entry (MAC 00155d005505, interface 12, state Stale) in 15 ms.
* Target check: `10.77.0.11` allowed (MAC match on interface 12, source 10.77.0.1). **Refused:** `127.0.0.1`, `169.254.169.254`,
  `168.63.129.16`, `::ffff:127.0.0.1`, the host's LAN address `172.16.0.85` and another LAN address (`172.16.0.45`), the host's
  own `10.77.0.1`, `evil.example` (all `target_not_vm_address`); `10.77.0.12` (the other guest, off) and `10.77.0.50`
  (nothing there) `address_unknown` after one ARP request.
* A whole guest relay to 10.77.0.11:3389: opened, an X.224 connection request went out, the real RDP server answered
  (`03 00 00 13`), closed by `relay_close` with the reason. Bytes that are not RDP from the viewer closed it with `not_rdp`.
* A whole console relay to the real VMMS on 127.0.0.1:2179: opened with the right PCB (VMMS kept the connection, waiting for the
  TLS hello); the PCB of another VM closed it with `pcb_mismatch` and sent nothing to VMMS.
* A forged guest address through the manager (`127.0.0.1`, `172.16.0.85`): refused, no connection to the target, no relay left.
* Windows-only tests on the host: `TestRowLayout`, `TestWindowsNeighbors`, `TestWindowsSnapshotOfNoVM`, `TestDialLiteral` passed.
* **Found on the host and fixed:** the script was first fed on standard input (`-Command -`), which PowerShell parses line by
  line and which broke it (`-EncodedCommand` now); and an emptied environment hid `COMPUTERNAME`, so Hyper-V's cmdlets saw no VM
  (the agent's own environment is kept now).
* **Not proven on a real host:** a changed IP or MAC between check and connect (tests only), the console with a real VMConnect
  client (the spike did that), `Resolve` (the entry was already there).
