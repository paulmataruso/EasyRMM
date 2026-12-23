/** What each refusal code of the export, import and move scripts says to a person. Codes already in `core/refusals.ts` are not repeated. */
export const TRANSFER_REFUSALS: Record<string, string> = {
  staging_path: "That folder holds a file that is still being written. Wait for the export or download to finish, or pick another folder.",
  import_disk_outside:
    "The virtual machine names a disk that is not in the folder you chose, or that another virtual machine uses. EasyRMM never attaches a disk from somewhere else. Nothing was registered. Export the virtual machine again, or pick the folder the export made.",
  import_incompatible: "Hyper-V says this virtual machine cannot be registered here. The reason is shown with it. Nothing was registered.",
  import_changed: "The virtual machine in that folder is not the one that was checked. Check the folder again.",
  version_unsupported: "This virtual machine was made by a newer Hyper-V than this computer runs, so it cannot be imported here.",
  same_folder: "The virtual machine is stored in that folder already. Pick another folder.",
  csv_path_refused: "That path is on a cluster shared volume. Files there are moved with the cluster's own move, not from here.",
  disk_changed: "The drive holds a different disk now. Close this and open the menu again.",
  // Images (WP-I). file_type and iso_missing say what the virtual disks table says (the same words win, whichever table is read last).
  file_type: "That kind of file cannot be used for this. Disks are .vhdx and .vhd files, and DVD images are .iso files.",
  iso_missing: "That image file is not there. Pick the .iso file again.",
  url_refused: "That address cannot be used. Only https addresses of a host on the internet are downloaded from.",
  url_unreachable: "The server of that address did not give the file. Check the address, then try again. Nothing was downloaded.",
  iso_size_unknown: "The server does not say how large the file is, so EasyRMM cannot reserve room for it or check its size. Nothing was downloaded.",
  iso_too_large: "That file is larger than the 16 GiB an image download may be. Nothing was downloaded, or what was is not used. Roll back removes it.",
  iso_hash_mismatch: "The downloaded file is not the one that was asked for: its SHA-256 is different from the one you gave. It was not given a name and cannot be used. Check the address and the SHA-256, then download again.",
  job_unknown: "The download job cannot be found or has not finished, and EasyRMM does not guess. Roll back removes what was written; or start the download again.",
  iso_busy: "A download of EasyRMM is still writing to that file. Follow it in Tasks.",
  iso_mounted: "A virtual machine, or a checkpoint of one, has that image in a drive. Eject it there first.",
  iso_not_ready: "That image is not finished: it is empty, or a download is still writing to it. Wait for the download to end.",
  iso_move_open: "This virtual machine is being moved. Wait for the move to finish, or resume or roll it back in Tasks. Nothing was changed.",
  vm_operation_open: "Another operation of EasyRMM is open on this virtual machine. Finish, resume or close it in Tasks first. Nothing was changed.",
  drive_occupied: "That drive has another image in it. Eject it first.",
};
