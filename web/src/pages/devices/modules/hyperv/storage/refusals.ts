/** What each refusal code of the virtual disk scripts says to a person. Codes already in `core/refusals.ts` are not repeated. */
export const STORAGE_REFUSALS: Record<string, string> = {
  file_type: "That kind of file cannot be used for this. Disks are .vhdx and .vhd files, and DVD images are .iso files.",
  vhd_busy: "Another operation of EasyRMM is working on this disk. Follow it in Tasks, then try again.",
  vhd_in_use: "A virtual machine, a checkpoint or a DVD drive uses this file. Detach or eject it first.",
  vhd_is_parent: "Another disk depends on this one as its parent, so it is kept as it is. Merge or remove the disks that depend on it first.",
  checkpoint_chain: "A checkpoint of a virtual machine uses this disk. Remove the checkpoint first.",
  parent_missing: "The parent disk is not there. A differencing disk cannot be used without it.",
  vhd_differencing: "A differencing disk depends on its parent. To get one independent disk, convert it to a dynamic or fixed disk.",
  not_dynamic: "Only a dynamic or differencing disk can be compacted. A fixed disk is always its full size.",
  not_differencing: "Only a differencing disk can be merged into its parent.",
  not_larger: "The new size must be larger than the disk is now.",
  not_smaller: "The new size must be smaller than the disk is now.",
  below_minimum: "The disk cannot be made that small, or Hyper-V cannot tell how small it may be (a disk with no partition has no minimum). Shrink the partition in the guest first.",
  no_free_slot: "The virtual machine has no free slot for another drive.",
  boot_disk: "This is the disk the virtual machine starts from. Change its boot order first if you mean to remove it.",
  size_changed: "The disk has changed size since it was read. Read the list again and try once more.",
  iso_missing: "That image file is not there. Pick the .iso file again.",
};
