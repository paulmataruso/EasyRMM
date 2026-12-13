/** What each refusal code of the Create virtual machine scripts says to a person. Codes already in `core/refusals.ts` are not repeated. */
export const CREATE_REFUSALS: Record<string, string> = {
  vhd_busy: "A virtual machine or checkpoint already uses that disk, or has the parent disk attached, or a running machine has the disk to copy. Use a copy of it, or a disk no machine uses.",
  switch_missing: "The virtual switch is not there any more. Pick another one, or leave the machine unconnected and connect it afterwards.",
  iso_missing: "The ISO file is not there. Pick it again, or leave it out and attach one later.",
  parent_missing: "The parent disk is not there, or is not a virtual disk. Pick it again.",
};
