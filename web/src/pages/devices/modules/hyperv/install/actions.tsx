import type { Device } from "../../../../../api/types";
import type { VmAction } from "../vmRegistry";
import type { VmRow } from "../types";
import { InstallDialog } from "./InstallDialog";

/** Why an install cannot start now, or null: the VM must be running (a stopped one has no guest to put the installer in). */
export function installBlock(vm: Pick<VmRow, "state">, _device: Device): string | null {
  if (vm.state !== "running" && vm.state !== "running_critical") return "Start the virtual machine first. The install needs it running.";
  return null;
}

/**
 * The agent install's line of the VM registry (vmRegistry.ts adds it with one spread), so the row menu, the right-click menu and the detail
 * header show it the same. It needs hyperv.manage; the dialog asks for a second factor and the VM's name, and the server checks
 * enrollment.manage at the site that is chosen. The dialog says first that the VM needs a network path to the EasyRMM server.
 */
export const INSTALL_ACTIONS: readonly VmAction[] = [
  {
    key: "install_agent",
    label: "Install EasyRMM agent",
    permission: "hyperv.manage",
    tier: 3,
    order: 60,
    when: (vm: VmRow) => !vm.incomplete,
    unavailable: (vm: VmRow, device: Device) => installBlock(vm, device),
    dialog: InstallDialog,
  },
];
