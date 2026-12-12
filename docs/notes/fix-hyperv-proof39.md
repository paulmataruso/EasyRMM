# fix/hyperv-proof39 (rc.39 Hyper-V proof: FAILs 1.2, 2.6, 4.3 and the install defect 5b)

Branch from rc.39 (a1281a41). No migration.

## 1.2 Orphan VM-connect grants

**Cause (reproduced on HV1):** `Remove-ConsoleAccount` in `agent/hvrelay/account.ps1` called `Get-VMConnectAccess -VM $v` and
`Revoke-VMConnectAccess -VM $v`. Neither cmdlet has a `-VM` parameter (only `-VMId` and `-VMName`); on HV1 the call fails with
"parameter name 'VM' is ambiguous". The script ran both inside `try { } catch { }` with `SilentlyContinue`, so the revoke never ran
and the user was deleted anyway, leaving a grant that names an unresolvable SID. The CI harness (`scripts/ci/test-console-account.ps1`)
stubbed the cmdlets with a `-VM` parameter, so it passed.

**Fix:** both calls use `-VMId` and `-ErrorAction Stop`; a failed revoke stops the removal of the user (the next call, or the sweep
at the agent's start, tries again). The sweep also revokes orphan grants: a grant whose name is a SID of this computer's own
domain (RID 1000 or more) that Windows cannot translate. Get-VMConnectAccess lists a grant by name while the account exists, so the
owner's own grants never match. The harness stubs now have the real parameter sets and test the failed revoke and the orphan sweep.

**On HV1 (proved with the changed script):** create then remove leaves no grant; a sweep removed the 7 orphans (RID 1011 to 1017)
plus one made by the reproduction (1018). No `EasyRMM-C-*` account is left.

## 2.6 EasyPatchAgent stays after a removal from the console

**Cause:** `removeOnRequest` (the server's signed uninstall instruction) removed the service, MeshAgent and the files, but not the
EasyPatch agent; only `uninstallAll` (the command line) called `easypatch.Remove`. **Fix:** `removeOnRequest` calls it too (through
`removeEasyPatch`, a variable the tests replace); a failure goes into the removal report and never stops the removal.

## 4.3 Guest RDP to an unlinked Linux VM

**Cause:** the server's checks (`CheckGuestTarget`) knew only addresses; `authorize` looked at the guest's platform only for a linked
device, and the VM here was unlinked. **Fix:** `console_info` now returns `guestOs` from Hyper-V's Key-Value Pair Exchange
(`Get-GuestOsHint`, moved into `hvlib` so every module shares it). hv-lin-a's KVP service reports NoContact on HV1 (no KVP daemon in
the guest), so when the exchange says nothing and the VM is generation 2 with the Secure Boot template
`MicrosoftUEFICertificateAuthority` or `OpenSourceShieldedVM` (what Hyper-V sets for Linux; verified on HV1: hv-lin-a has it,
hv-win-a has `MicrosoftWindows`) the hint is `linux`. The server refuses a `linux` VM with the new code `guest_not_windows`, and also a
linked guest computer whose platform is Linux. A generation 1 Linux VM with no KVP daemon is still not detected (unknown is allowed).

## 5b Stale link: enrolled_unverified, Link finds no candidate, 500 on force-remove

Three causes, each reproduced with an integration test:

1. **500:** deleting a device whose EasyPatch agent is linked fires `devices_easypatch_forget`, which does
   `INSERT INTO easypatch_removals ... ON CONFLICT DO NOTHING`. The table's SELECT policy lets only the system scope read the new
   row (device_id is NULL), so under the caller's scope Postgres raised "new row violates row-level security policy". `retire` now
   runs in the system scope (the right is checked first, as the agent's own removal report already does).
2. **Dangling link:** `hyperv_guests.guest_device_id` is `ON DELETE SET NULL`, which left `link_state = 'linked'` with no computer.
   Every later install found its VM "linked" and ended `enrolled_unverified`. Deleting a device now sets its VMs to `none`.
3. **Stale link held by an offline computer:** `OnEnroll` only linked a VM whose state was not `linked`. A link to a computer
   that is gone or not online is now released (the old computer is added to `refused`), and the install's computer takes the VM
   with `install_token_unconfirmed`; the audit row says `replacedStaleLink`. A link to an online computer is kept as before.
   "Link finds no candidate" came from this: the new computer was never a candidate while the old link held the VM.

## What the rc.40 proof must show
- Console session ends on every path (viewer close, operator end, agent kill): `Get-VMConnectAccess` lists no new SID.
- Console from `Remove` on a Windows device: `EasyPatchAgent` service and `C:\Program Files\EasyPatch` gone (not proved here:
  the Windows MSI removal itself).
- Guest RDP to hv-lin-a (unlinked) gives 409 `guest_not_windows`; to hv-win-a still works.
- Install onto a VM with an offline linked computer ends `done` with `install_token_unconfirmed`; force-remove of a linked
  computer gives 204 and the VM shows unlinked.

## Follow-up: the second HV-WIN-A record (d3e83615) and the old one's patching state

- **d3e83615** is a "discovered" record: MeshCentral's node sync (`remote/service.go`) makes a device with no EasyRMM agent for every Mesh node
  it sees, and keeps it while the node exists. A MeshAgent that connects during an install, then a guest restored from a checkpoint, leaves the
  node (and so the record) behind. `end()` of an install now takes the record made since the install began, in its site, with no agent and the
  VM's name (`dropDiscovered`), and puts its node on the retired list so MeshCentral drops it and the sync does not make it again.
  A record older than the install, or of another name, is never touched.
- **c251058f**: the engine's `CreateOrReuseEndpointAsync` re-associates an endpoint when an agent is reinstalled on the same machine (same SMBIOS
  UUID and hostname, same organization) and **revokes the old credentials**. So yes: a reinstall into the same VM rotates the credential of the
  older record's endpoint, and the old record then reads "not one of the endpoint's active credentials". The two records are one machine; there is
  nothing to repair on the old one, and it must be removed (the owner's to do). Not changed: the engine's behaviour is right for a reinstall.
