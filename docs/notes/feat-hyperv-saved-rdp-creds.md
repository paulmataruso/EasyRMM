# feat/hyperv-saved-rdp-creds

## What changed (for the changelog)
- The Hyper-V VM guest remote desktop dialog now offers the same saved-credential choice as a device's remote desktop: pick a
  saved credential (the first is chosen by default), or type an account and tick "Save this account for next time".
- The VM console's typed host-account form (the fallback when the one-click temporary account cannot work, such as on a
  domain controller) has the same "save" tick. A saved host account is marked for VM consoles and opens by id next time.
- Both dialogs use the one component (`AccountChooser`, which wraps device RDP's `RdpChoiceList`) and the one store
  (`device_rdp_credentials`) and API (`/devices/:id/rdp-credentials`). No second store, no new route, no contract change.

## What already existed (found, not built)
ADR-0079 as amended by ADR-0104 already had the server side: `rdpcreds.Service.OpenForHyperv`, the relay's `savedId` input,
the `vm-console` flag route, and the console dialog listing flagged host credentials. Only the guest dialog (`saved={[]}`)
and the "save" step were missing, so the change is in the web and in tests. The relay package is untouched.

## Whose credential is it (scope reasoning)
- Console: the account is an account of the Hyper-V host (Hyper-V Administrators), so the credential belongs to the host
  device and must be marked "allowed for VM consoles". The save tick sets that mark (same step-up and rules as the flag route).
- Guest RDP: the account is inside the VM's Windows, so it belongs to the computer the VM is linked to (the linked guest
  device). The server already resolves it against that device (`checkCredential`), with the guest's organization and site.
- A VM that is not linked to a computer has no device to hold a credential, so it has no saved choice and no save tick; the
  person types the account. Keeping it against the host with a VM id would need a second scope in the store, which was not wanted.
- Permissions and checks are device RDP's: the person's own credential (or the shared one), the right to use remote desktop,
  `device.rdp_credentials.save` to save, step-up within the window, dev scope, organization match.
- The save tick replaces the person's own saved credential for that computer, as "Save" does on a device. The tick is hidden
  for a person without the save right and for an unlinked VM.

## How the secret is handled
The password goes browser to server once, in the same PUT a device's save uses, and never comes back. The open request then
carries only `savedId`; the relay opens the password server-side (`OpenForHyperv`), holds it in memory until the handshake and
zeroes it. The audit records name the purpose and VM id (`rdp_credential.used`, `rdp_credential.use_denied`), never a secret.

## Proven
- Web vitest (`vmaccess.test.tsx`): guest picks the linked computer's saved credential and sends only its id; typed + save
  PUTs then opens with the id and the password is in no later body or in the page; no tick for an unlinked VM or without the
  right; console save marks it for consoles; a refused save opens nothing. `tsc` clean; all `src/pages/devices` tests pass.
- Go integration test `TestOpenForHypervGuestRDP` (rdpcreds): own guest credential opens; another organization, a person
  without the right and a deleted credential are refused; no password in the audit log. It needs a database, so it runs in CI
  (`integration-tests.yml`); not run locally.
- Not proven on a real Hyper-V host or VM.

## Not done
- No label field in the tick (the user name is the label), as for the empty label in device RDP.
