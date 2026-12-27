/** What each refusal code of the guardian scripts (W3-6a) says to a person. Codes already in `core/refusals.ts` are not repeated. */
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
};
