# fix/hyperv-rc33-proof (rc.35)

What the rc.33 real-host proof of the Hyper-V VM agent install and guest remote desktop found, and what was done.

## Changes (for the changelog)

- **Linux install start and clean-up no longer fail with `bad_params`.** Cause: the server sends `vmName` (the confirmed subject) with the
  Linux start and clean-up; the agent's struct (generated from `internal/hvaccess/contract.json`) had no such field and its decoder refuses
  unknown fields. `vmName` is now in the contract for both. New test `agentinstall/params_test.go` builds the real parameters of the check,
  start and clean-up for both systems and runs them through the server's action validation and the agent's real handlers; a second test
  checks every parameter a native action declares is a field of the contract struct. The relay's two natives were checked: they match.
- **The server refuses guest remote desktop to the host's own addresses.** Cause: `console_info` was a read with no `Freshness`, so the
  server stored no snapshot and `checkGuestTarget` fell open. It now has `Freshness` of one minute (`winmod/hyperv/access`). With no facts,
  old facts (over ten minutes) or facts it cannot read, the open is refused with the new code `console_info_needed` (fail closed), and the
  dialog (`useOpenSession`) reads `console_info` again and retries once. Test `jobs/winmod_hyperv_consoleinfo_integration_test.go` runs the
  real action through the run path with the proof's real-shaped result, then the relay's exported `CheckGuestTarget` on the stored row.
- **I3:** a second Install (or Check) while an install is open says `already_running`; the install's own journal entry no longer answers
  `vm_busy` first.
- **Names the agents use.** The check (Windows and Linux) now looks up and reaches, from inside the guest, the patching engine's public
  address and MeshCentral's (new optional `alsoUrls`, filled by the app from the engine connection and the Mesh follower). A failure is
  refused before any token is minted, with `guest_no_dns`, `guest_no_route`, `guest_tls_refused` or `guest_proxy_required`, and the step
  (`checking_other_*` on Windows, `other_server` on Linux) and the host name in `address`.
- **`EasyRMM-InstallClean-<id>` task** is removed by the installer's own script when its work is done (success, failure and the cancel path
  where the installer rolls itself back).
- **Device removal removes both agents.** The uninstall (the agent, run by the server's removal) removed the EasyRMM agent and MeshAgent
  only. It now also removes the EasyPatch agent: Windows Installer's product (found by its name in the uninstall list), then any service and
  folder left; Linux: the package that owns the program, found with `dpkg -S` or `rpm -qf`, removed with apt-get or dnf. A failure is logged and the uninstall
  goes on.
- **`already_installed` means a running, enrolled EasyRMM agent.** Less is `partially_installed`: the check is green, the dialog says so and
  Install repairs it (the installer reinstalls over an existing identity of the same server). A folder alone is nothing.
- **I10:** the server bounds the probe's guest text again (`probeDecode`: name 100 characters, at most 16 addresses of 64, no control
  characters); web test with markup, line breaks and 600 characters.
- **I11:** covered by `TestEnrollmentThatContradictsTheVm` and the single-use token check.

## Proven where

- In tests only (this session had no machines): everything above. The PowerShell block's classification was run in the PowerShell 7.4
  container with stubs for the Windows-only cmdlets (parse of the generated scripts clean; already_installed only for a running enrolled
  service; stopped service, identity alone, patch agent alone and a folder alone all pass the gate). The Linux checks ran against the fake
  guest and the Debian/Rocky container tests were edited but not run here.
- Not proven on a real Windows guest: the other-names loop, the partial flag, the clean-task removal, `msiexec /x` of the EasyPatch agent.

## HV1 rerun must show

1. Guest RDP to 172.16.0.85 and 10.77.0.1: 409 `target_not_vm_address` from the server (not 201), with no job; with the facts gone, 409 `console_info_needed`
   and the dialog opening on its own retry.
2. Linux install: no `bad_params`; a unit starts and the device enrolls.
3. Second Install click during an install: `already_running`.
4. A Windows guest that cannot resolve the public name: the check is red with `guest_no_dns` and the name, and no token exists.
5. After an install and after a cancel: no `EasyRMM-InstallClean-*` task.
6. Remove the device: `EasyRMMAgent`, MeshAgent **and** `EasyPatchAgent` and its folder are gone; a new check is clean, not `already_installed`; a guest with the
   patch agent only says `partially_installed`.

## Not done

- ProgramData of the EasyPatch agent (its kept identity) is not removed by the uninstall; a reinstall reuses it.
