/** What each refusal code of the export, import and move scripts says to a person. Codes already in `core/refusals.ts` are not repeated. */
export const TRANSFER_REFUSALS: Record<string, string> = {
  staging_path: "That folder holds a file that is still being written. Wait for the export or download to finish, or pick another folder.",
  import_disk_outside:
    "The virtual machine names a disk that is not in the folder you chose, or that another virtual machine uses. EasyRMM never attaches a disk from somewhere else. Nothing was registered. Export the virtual machine again, or pick the folder the export made.",
  import_incompatible: "Hyper-V says this virtual machine cannot be registered here. The reason is shown with it. Nothing was registered.",
  import_changed: "The virtual machine in that folder is not the one that was checked. Check the folder again.",
  version_unsupported: "This virtual machine was made by a newer Hyper-V than this computer runs, so it cannot be imported here.",
  same_folder: "The virtual machine is stored in that folder already. Pick another folder.",
};
