/** What each refusal code of the checkpoint scripts says to a person. Codes already in `core/refusals.ts` are not repeated. */
export const CHECKPOINTS_REFUSALS: Record<string, string> = {
  checkpoints_disabled: "Checkpoints are turned off for this virtual machine. Turn them on in its settings first.",
  checkpoint_renamed: "This checkpoint was renamed since the list was read. Read the list again.",
  replica_checkpoint: "This checkpoint belongs to Replica. Manage it there.",
};
