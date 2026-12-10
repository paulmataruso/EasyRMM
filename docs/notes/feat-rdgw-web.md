# feat/rdgw-web (G6): the console side of the Remote Desktop app

Base: `origin/main` (rc.34), with `feat/rdgw-server` (G4a), `feat/hyperv-saved-rdp-creds` and `fix/office-button-placement` merged.

## What changed

* **One "Remote Desktop" entry** (`web/src/pages/devices/remoteApp/`). `REMOTE_KIND_NAMES.rdp` is now "Remote Desktop". In the
  device header it is a button that opens `RemoteDesktopDialog`; in the quick connect panel (list, tree, dashboard) it opens the
  same dialog. The dialog has **Open in the browser** (the ADR-0026 session, in a window or this tab) and **Open in Remote
  Desktop app** side by side, each with its own disabled reason. The entry is disabled only when neither can open
  (`remoteDesktopReason`); quick connect also shows for a device without MeshAgent when the app choice can open.
* **The download** (`nativeApp.ts`, `useNativeDownload`): POST, step-up through the API client's handler, the file saved from the
  JSON answer, then only the label, the time and the end time are kept. The one-line "what the app asks for" is in
  `NATIVE_ASKS`, the same for devices and VMs.
* **VM dialogs:** `ConsoleDialog` and `GuestRdpDialog` gain **Open in Remote Desktop app** beside **Open** (body `{front:"native",
  kind, ...}`; the console asks for `credential.temporary`, and on an `account_*` refusal shows A8's reason and the next click
  downloads for a host account). The saved sign-ins from `feat/hyperv-saved-rdp-creds` are untouched.
* **A8 password panel** (`PasswordPanel`): masked, Show, Copy, 60 s clipboard clear when the clipboard can be read, never in
  storage or a query cache, gone on close or navigation (state of the dialog only), dropped when the file's time runs out.
* **Sessions:** the device dialog lists native sessions with End (owner, or `device.configure`, as `EndDevice`); the Hyper-V list
  marks native rows "Remote Desktop app".
* **Removed:** `hostAddress.ts` and its test, `ReachabilityPanel` (the port 2179 panel; `useConsoleInfo` moved to
  `useConsoleInfo.ts`), `RDP_FILE_NOTE`, `rdpFilePath`, the address chooser and the "Direct, not using EasyRMM" section.

## Merge notes (for the integrator)

* `feat/rdgw-server` conflicted with main in `hyperv/relay` (main has atomic `tunable` with `Get`/`Set`; G4a had its own with
  `get`/`set`). Resolution: main's type, and `front.go` keeps lowercase `get`/`set` wrappers. The agent-lost check in `agent.go`
  uses real time (`time.Since`) as G4a's note asks. The contract's refusals are the union. `go build ./...` and `go vet` of the
  two packages pass; the relay tests were not run here.
* G4a's generated `contract.gen.ts` declared `SessionKind` twice (the `kinds` list and the `sessionKind` enum). The enum is
  renamed `relayKind` in `contract.json` and the files are regenerated (`gen.sh`). G4a/G0 should take this.

## Not done, and why

* **Client address, name and the address-mismatch mark on native rows:** the session JSON does not carry them (`relay.Session`
  has no such fields). The lists show kind, state and reason only. A server field would let the lists show them.
* **Internal-CA line:** shown always after a download, because the answer does not say whether the name is on an internal CA.
* **Contract fields `addresses`, `addressNames`, `addressKinds`, `defaultAddresses` of `console_info`:** still generated; only
  the removed direct file used them. Dropping them is a contract change (G0).
* **Naming:** the MeshAgent "Remote desktop" button and the new "Remote Desktop" entry differ only by a capital D, as the plan
  words them. Worth a second look at the older label.
* Vitest (all 2101 tests) and `tsc` pass; coverage floors and the Playwright job run in the web workflow.
