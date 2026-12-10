# feat/hyperv-simple (builder A): one-click Hyper-V access and saved accounts

Base: `origin/main` (rc.35, 44d8ed2d) merged with `origin/feat/rdgw-ci` and the final `origin/feat/rdgw-edge` (the merge was clean).
Migration prefix 99800. ADR taken: **0108** (0107 is the gateway ADR in the base; renumber if another branch took 0108).
Spec: `research/hv.md` with its "Decided after review" section. Packages built: HV-1, HV-2, HV-3, HV-5, HV-6 and the gateway as the
second way. HV-4 (the install) is builder B's (`feat/hyperv-install`, prefix 99850).

## What is built

* **HV-1 (pushed first, commit 55026e01).** `server/migrations/00211_saved_accounts.sql` and `server/internal/rdpcreds/accounts.go`:
  accounts at group, site and organization level (purpose host or guest, scope own or shared, sealed like device credentials,
  RLS, reseal on key rotation). `Service.Resolve(ctx, caller, deviceID, purpose)` returns the chain, device then group then site then
  organization, own before shared. Routes: `GET/PUT /api/v1/saved-accounts`, `DELETE /api/v1/saved-accounts/{id}`,
  `GET /api/v1/devices/{id}/saved-accounts/resolve?purpose=host|guest`. `OpenForSession` and `OpenForHyperv` open a saved
  account when the id is not a device credential, after the level, purpose, switch, person, dev scope and step-up checks.
  Builder B merges this branch and switches to `Resolve`.
* **HV-3 server.** `credential: {auto: true, noTemporary?}` in the relay open: the saved account that resolves for the host
  (console) or the linked guest, else the temporary account (A8, kept as the fallback), else the refusal `credential_needed`
  (new contract code; `gen.sh` re-run). `Resolver` is an optional interface of the relay's `Creds`.
* **HV-3 web.** The VM menu's Console and Remote desktop open a window at once (`oneClick.tsx`); the window
  (`LaunchedConsole.tsx`, `useLaunch.ts`) opens the session itself, shows the take-over warning in the window, and asks for one user
  name and password only when nothing applies (`AccountPrompt.tsx`), or when the host would not make the temporary account or did not
  take the account. The guest address is the first the host proves, the port 3389, no confirm word. Removed: `ConsoleDialog`,
  `GuestRdpDialog`, `AccountChooser`, `saveAccount`, the `useOpenSession` hook, `RdpChooser`.
* **HV-2.** Hyper-V tab section **Credentials** (`credentials/`): what a console and a remote desktop would use now and where it is
  inherited from, plus one editor per level (this computer, group, site, organization). The same editor is on the **Remote access**
  tab of an organization, a site and a group. A Windows computer's own remote desktop uses `resolve` too: the chooser before the
  session is gone.
* **HV-5.** `remote.StartSession` refuses RDP for a device that is not Windows. `MenuButton` has a split mode (`onMain`): one click
  opens the window, the arrow holds "Open in this tab" (device header buttons, the terminal in the trust and key cards) and, for
  Remote Desktop, "Open in Remote Desktop app". Quick connect has the app as an icon beside the tab icon. A VM linked to a computer
  that is not Windows has no Remote desktop (`DeviceRef.platform` is now in the guest-link answer).
* **Gateway as the second way.** The side-by-side `RemoteDesktopDialog` is now `RemoteDesktopAppDialog`: it makes the file when it
  opens. VM menu lines: "Console in the Remote Desktop app", "Remote desktop in the Remote Desktop app". **Bug found and fixed:** the
  web saved the base64 text of `rdpFile` as the file; it now saves the decoded UTF-16LE bytes (`rdpFileBytes`), the follow-up item
  from the gateway's integration notes.
* **HV-6.** Removed the notes on the organization's Virtual machines tab (the "only the first ... shown" alert and the empty-state
  line). `InstallDialog.tsx:315` "What the host can see" belongs to builder B's install refactor and was left to it; the guest
  dialog's note went with the dialog.

## Departures from the spec

* One extra table (`saved_accounts`) for the levels above a device, not an extended `device_rdp_credentials`: the device table's
  sealed passwords are bound to the device, and the guest and shared paths read it in many places. `Resolve` spans both.
* The "Save for this site" tick of the prompt keeps the account for the **computer** (the host, or the linked guest), as before.
  Site, group and organization accounts are made in the Credentials editors.
* `HV-7` is not "park": the gateway is built as the second way (the review's decision).
* Org-level saved accounts and the Remote access tab need MeshCentral remote access on, like every saved credential (the service
  is built there).
* The guest address of a one-click remote desktop is not shown or chosen; if the host has none the window says why.

## What a real-machine proof must show (vCenter Hyper-V host)

* Console with a saved **host** account at organization level, then site, then the host: the lowest wins; the audit row names the level.
* Console with nothing saved: the temporary account, no prompt. On a domain controller or a host that refuses it: the prompt in the
  window with the reason; a typed account works; "save" keeps it for the next click.
* Guest remote desktop with a **guest** account at the site; with none: the prompt; a Linux-linked VM has no Remote desktop.
* **Console in the Remote Desktop app** and **Remote desktop in the Remote Desktop app**: the file is saved as UTF-16 with a byte
  order mark and opens in the real mstsc (this was not true before the decode fix).
* A Windows computer's own remote desktop signs in with the account of its site without a question; a Linux computer cannot start RDP.
* Resize and window behaviour are VIEW's, not this package's.

## Tests and gates

* Go: `rdpcreds` (levels, resolve, open, delete, reseal, edges), `app` (HTTP routes), `hyperv/relay` (auto account). Integration
  runs need `EASYRMM_TEST_DATABASE_URL`.
* Web: vitest (2131 pass), Playwright `e2e-hyperv/hyperv-dialogs.spec.ts` (11, one-click windows, prompt, app file, credentials),
  `e2e/rdp-credentials.spec.ts` updated.
