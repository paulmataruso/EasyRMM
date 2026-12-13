import { createElement } from "react";
import type { HyperVArea } from "../area";
import { ExportDialog } from "./ExportDialog";
import { ImportWizard } from "./ImportWizard";
import { MoveStorageDialog } from "./MoveStorageDialog";

/** WP-T: what the Export, import and storage move package adds to the tab (the Import button, the Export and Move storage menu entries). Export of a checkpoint is in `nodeActions.ts`. */
export const TRANSFER_AREA: HyperVArea = {
  vmActions: [
    {
      key: "export",
      label: "Export...",
      permission: "hyperv.manage",
      tier: 1,
      order: 60,
      when: (vm) => !vm.clustered && !vm.incomplete,
      dialog: (p) => createElement(ExportDialog, { device: p.device, vm: p.vm, onClose: p.onClose }),
    },
    {
      key: "move_storage",
      label: "Move storage...",
      permission: "hyperv.manage",
      tier: 2,
      order: 61,
      when: (vm) => !vm.clustered && !vm.incomplete,
      dialog: (p) => createElement(MoveStorageDialog, { device: p.device, vm: p.vm, onClose: p.onClose }),
    },
  ],
  toolbar: [{ key: "import", label: "Import", permission: "hyperv.manage", dialog: ImportWizard }],
  views: [],
  sections: [],
};
