import type { HyperVArea } from "../area";
import { OpenSettings } from "./OpenSettings";
import { RenameVmDialog } from "./RenameVmDialog";
import { SettingsView } from "./SettingsView";

/**
 * WP-SET: what the VM settings package adds to the tab: the Settings view of a VM (`view=settings`), a menu entry that opens it, and
 * Rename (a change of the general settings that names only the new name), from
 * the list, the right-click menu and the detail's header. Viewing needs `hyperv.view`; each save needs `hyperv.manage` (the TPM off and the
 * version upgrade, `hyperv.destroy`), which the view checks. The cards of other packages are in `cards.ts`.
 */
export const SETTINGS_AREA: HyperVArea = {
  vmActions: [
    { key: "settings", label: "Settings", permission: "hyperv.view", tier: 1, order: 40, when: (vm) => !vm.clustered && !vm.incomplete, dialog: OpenSettings },
    { key: "rename", label: "Rename…", permission: "hyperv.manage", tier: 2, order: 41, when: (vm) => !vm.clustered && !vm.incomplete, dialog: RenameVmDialog },
  ],
  toolbar: [],
  views: [{ id: "settings", label: "Settings", permission: "hyperv.view", component: SettingsView }],
  sections: [],
};
