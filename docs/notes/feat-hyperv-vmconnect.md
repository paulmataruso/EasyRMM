# feat/hyperv-vmconnect: WP-A5, the VM console and guest remote desktop in the console (Hyper-V access, step 4c)

Branch `feat/hyperv-vmconnect`, from `origin/int/hyperv-access` (draft PR #165). Plan: `HYPERV_ACCESS_PLAN.md` rev 2, sections 4, 5, 6.4, 11 and 12 (row WP-A5).

## What is built

| Where | What |
|---|---|
| `web/.../hyperv/vmRegistry.ts` | Two new `VmAction` fields, `alsoPermission` (a second right a line needs) and `unavailable` (a sentence that disables the line), and `actionBlock`, the one function the row menu, the right-click menu and the detail header ask. |
| `web/.../hyperv/access/actions.tsx` | The two registry lines, **Console** (`device.remote_desktop` and `hyperv.console`) and **Remote desktop through the host** (`device.remote_desktop`). Hidden when not allowed; disabled with a sentence when the VM is not running, running critical or paused, or the host's agent does not list `native.hyperv_relay.v1`; also disabled with the module's offline sentence (tier 2). |
| `ConsoleDialog.tsx` | The host-account note, the account chooser (saved accounts marked "allowed for VM console", or typed), **Open**, **Download .rdp file** with "Works only where your network allows port 2179 to the host.", and the reachability panel. |
| `GuestRdpDialog.tsx` | The addresses the host verified (the VM's own report only marks "Suggested"), the port (another port needs `port:<n>` typed), a typed account, and the sentence that an enrolled guest uses its own Remote desktop. |
| `AccountChooser.tsx`, `RdpCredentials.tsx` | The chooser is the device remote desktop's own: `RdpChooser`'s radio list was moved into `RdpChoiceList` and both use it. |
| `useOpenSession.ts`, `SessionNotices.tsx` | The open request, the **take-over warning** (the answer's `takesOver`: "Someone already has this console open. Opening it will disconnect them."; declining ends the waiting session), the blocked-window button, and the progress text. |
| `SessionsList.tsx`, `tasks/Tasks.tsx` | The **Sessions** group on the host's Tasks section: who, VM, kind, state, started, ends, and **End** for the session's owner or anyone with `hyperv.manage`. |
| `ConsoleSessionPage.tsx` | "Connecting through the host… this can take up to 15 seconds", then "Still connecting…"; gives up with the contract's `setup_timeout` sentence at `setupSeconds + 10`. |
| `server/internal/hyperv/relay` | `Service.EndForDevices` and the `device_moved` close reason; the session list's `endsAt`. |
| `server/internal/devices/move.go`, `app/hypervrelay.go` | `OnLeftOrganization`: a move to another organization calls the relay after it commits. |
| `server/internal/winmod/hyperv/access` | `console_info` now also lists the verified guest addresses (`guestAddresses`, `guestSuggested`, `guestPath`) and accepts Paused. |
| `internal/hvaccess` | `ParsePCB` accepts guacd's real PDU (see Found). |
| `scripts/e2e/hyperv-console.sh`, `web/e2e-hyperv/`, `web/playwright.hypervconsole.config.ts`, `web/vite.hypervconsole.config.ts` | The end-to-end run against real software (see Proven). |

## Found by running the real guacd

* **The console would have failed on a real host.** Real guacd 1.6.0 (`security=vmconnect`) sends the pre-connection PDU with **two terminating NULs** and counts both in `cchPCB` (94 bytes for a 36-character ID). `ParsePCB`, written from the contract's own synthetic PDU, accepted one NUL, so the agent's relay would have closed every console with `pcb_mismatch`. VMMS accepts the form (the spike's console sessions through guacd). `ParsePCB` now takes one or two NULs and no more; the real bytes are a test vector (`TestParsePCBFromRealGuacd`, with the fuzz target still green). **P-A must re-prove the console on HV1 through the real agent.**
* `console_info` refused Paused (`stateOk` was Running only) although the contract, the server and the plan accept it; fixed in the script.

## Timing (decision 5 of the brief)

Measured: with a stand-in agent that answers at once, the server's open request takes 45 to 126 ms, the agent is ready 51 to 141 ms after the open, the viewer's first frame arrives 0.4 s after it connects, and guacd to a real xrdp draws its first image after 3 to 10 s of the RDP server's own start-up. So the 7 to 9 s of an open on HV1 is the agent's one PowerShell host read (WP-A3 measured 5 to 10 s as SYSTEM), not the server or guacd.

What it meant for the limits (`contract.json`, regenerated, never over 60 s):

| Limit | Was | Now | Why |
|---|---|---|---|
| `setupSeconds` (open to agent ready) | 20 | **30** | 7 to 9 s measured, 15 s on a slow host, still fits twice over. Also the agent's own setup wait. |
| `agentTokenSeconds` | 20 | **45** | The token starts at the open, and the agent reads the host before it dials; 20 s left 11 s of room, which one slow read uses up. |
| `pendingReapSeconds` | 30 | **45** | It must be longer than setup plus guacd's own connect, or the reaper would close a session still inside its setup. |
| `ticketSeconds` | 30 | 30, unchanged | The viewer redeems it at once and then waits for the agent; the wait is bounded by setup, not by the ticket. |

The viewer's tunnel has no receive timeout of its own (the stock tunnel's 15 s does not apply), so it waits for the server's answer; the page now says what it is doing and gives up 10 s after the server's own limit.

## Departures from the brief

* **The `.rdp` builder was already in the server** (A2's `relay.RDPFile`, served by `GET .../console.rdp`); the dialog downloads from it. A web copy would be a second builder. I added the golden-file tests (`rdpfile_test.go`, three files in `testdata/`) and the refusal cases.
* **Verified guest addresses come from `console_info`.** No server endpoint listed them. The new fields are read from Hyper-V's own configuration and the host's neighbour table (the VM's switch, the VM's MAC), like the agent's proof, and the agent proves the address again at connect. **Not run on a Windows host**: the PowerShell addition is checked by the pin, the AST and safety tests only. P-A must read it on HV1.
* **The guest dialog has no saved-account choice.** The plan lets a *linked* guest's saved credential be used, but the VM-to-device link is WP-G's and is not in this branch's types, so the dialog takes a typed account only.
* **The reachability panel does not compare the host's addresses with the operator's.** No API tells the page the operator's address as the server sees it, and a browser does not know its LAN address. The panel says "Not tested from your computer".
* **The real end-to-end uses an xrdp container and a stand-in tunnel, so the guest remote desktop (`security=any`) draws a real frame; the console (`security=vmconnect`) is proven only as far as its first bytes** (the pre-connection PDU reaches the target through the real relay and guacd). VMMS cannot be run here, and xrdp does not speak the console's CredSSP-without-X.224 handshake.
* **Device move**: the sessions end through a hook after the move commits, with a new close reason `device_moved` (WebSocket 4019), not inside the move's transaction.

## Proven where

* **Real software on the dev machine** (`scripts/e2e/hyperv-console.sh`; guacd 1.6.0 on an isolated bridge, the real relay, xrdp, a stand-in agent tunnel, Chromium): the relay draws `size`, `img` and `blob` instructions from a real guest session, the pre-connection PDU of a console arrives through the relay, and the real viewer page paints the RDP server's screen on its canvas. Nothing was run on HV1 or any owner machine.
* Tests: `vmaccess.test.tsx` (the matrix, both dialogs, take-over, step-up, sessions), the Playwright dialogs spec, `TestHostMovedEndsItsSessionsWithAnAuditLine`, `TestMoveToAnotherOrganizationEndsAccessSessions`, `TestRDPFileGolden`.
* **Not proven:** the `.rdp` file in real `mstsc` (an owner step; the spike found FreeRDP does not complete a session from an imported file, so no automated client vouches for it); the console through the real agent and VMMS (P-A); the guest-address read on a real host.
