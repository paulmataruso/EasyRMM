import type { HyperVArea } from "../area";
import { CreateWizard } from "./CreateWizard";

/** WP-C: what the Create virtual machine package adds to the tab: the New VM button of the VM list. */
export const CREATE_AREA: HyperVArea = {
  vmActions: [],
  toolbar: [{ key: "new_vm", label: "New VM", permission: "hyperv.manage", dialog: CreateWizard }],
  views: [],
  sections: [],
};
