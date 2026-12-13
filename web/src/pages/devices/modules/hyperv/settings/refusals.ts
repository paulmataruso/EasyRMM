/** What each refusal code of the VM settings scripts says to a person. Codes already in `core/refusals.ts` are not repeated. */
export const SETTINGS_REFUSALS: Record<string, string> = {
  memory_rule: "These memory sizes do not fit together. Sizes are in steps of 2 MiB, at least 32 MiB, and the minimum cannot be above the startup size or the startup size above the maximum.",
  vm_incomplete: "Creation of this virtual machine was interrupted, so its settings cannot be changed. Delete it from the list.",
  already_latest: "This virtual machine is already at the newest configuration version this computer supports.",
  has_checkpoints: "This virtual machine has checkpoints. Delete them first: Hyper-V does not upgrade a virtual machine that has any.",
  metering_off: "Metering is off for this virtual machine, so there is nothing to reset. Turn it on first.",
};
