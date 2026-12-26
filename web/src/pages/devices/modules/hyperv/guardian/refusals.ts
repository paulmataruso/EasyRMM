/** What each refusal code of the guardian scripts (W3-6a, W3-6b) says to a person. Codes already in `core/refusals.ts` are not repeated. */
export const GUARDIAN_REFUSALS: Record<string, string> = {
  guardian_unavailable: "This host has no Host Guardian client, so it has no guardian to share and cannot read a key protector.",
  guardian_missing:
    "That host has no local guardian yet. Hyper-V makes one the first time a virtual machine's TPM is turned on there: turn on the TPM of any virtual machine on that host, then try again.",
  guardian_mismatch:
    "The other host's guardian does not match what the server read on it, or it is not a guardian's public part. Nothing was changed. Read the other host again and retry.",
  tpm_off: "This virtual machine's TPM is off, so there is nothing another host would need to open.",
  protector_unreadable: "The Host Guardian client could not read this virtual machine's key protector. Nothing was changed.",
  tpm_owner_missing:
    "This host does not hold the keys of the guardian that owns this virtual machine's TPM, so it cannot let another host open it. Do it on the host that made the TPM.",
  already_granted: "The other host can already open this virtual machine's TPM. Nothing was changed.",
  // The guardian copy (W3-6b).
  guardian_not_exportable:
    "That host does not hold the guardian's private keys in a form it can export (a guardian copied to it never is), so the guardian cannot be copied from there.",
  guardian_here: "This host already holds that guardian's keys, so there is nothing to copy. Nothing was changed.",
  guardian_copy_open: "Another copy of this guardian to this host is still open. Finish or cancel it in Tasks first. Nothing was changed.",
  copy_not_waiting: "This host is not waiting for the guardian any more, so nothing was imported. Read the copy again in Tasks.",
  key_missing:
    "This host's one-time key for the copy is gone, so the guardian cannot be opened here. Cancel the copy and start it again. Nothing was added.",
  envelope_invalid:
    "What the other host sent could not be opened here (it was changed on the way, or made for another copy). Nothing was added. Start the copy again.",
  guardian_not_imported: "EasyRMM removes only the guardians it added to a host. This one was made another way, so nothing was removed.",
  guardian_in_use:
    "A virtual machine on this host needs this guardian (its key protector names it, or EasyRMM cannot tell), so it would not start without it. Nothing was removed.",
};
