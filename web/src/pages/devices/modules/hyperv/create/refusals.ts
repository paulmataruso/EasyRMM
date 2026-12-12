/**
 * What each refusal code of the Create virtual machine scripts says to a person. Codes already in `core/refusals.ts` are not repeated.
 *
 * A missing ISO, parent disk or source disk is `not_found` (the server settles a refusal before the host's journal as "not started" by a fixed
 * list of codes, contract section 7.1); the script's own message names the file, and the wizard shows it.
 */
export const CREATE_REFUSALS: Record<string, string> = {
  vhd_busy: "A virtual machine or checkpoint already uses that disk, or has the parent disk attached, or a running machine has the disk to copy. Use a copy of it, or a disk no machine uses.",
  switch_missing: "The virtual switch is not there any more. Pick another one, or leave the machine unconnected and connect it afterwards.",
};
