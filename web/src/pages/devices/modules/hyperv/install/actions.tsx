import type { Device } from "../../../../../api/types";
import type { VmAction } from "../vmRegistry";
import type { VmRow } from "../types";
import type { GuestLink } from "../links/links";
import { InstallDialog } from "./InstallDialog";

/** Why an install cannot start now, or null: the VM must be running (a stopped one has no guest to put the installer in) and not linked to an enrolled computer
 * already. Whether the guest is Windows is told by the dialog's probe, which refuses a Linux guest before it asks for anything. */
export function installBlock(vm: Pick<VmRow, "state">, _device: Device, link?: Pick<GuestLink, "linkState" | "guest">): string | null {
  if (vm.state !== "running" && vm.state !== "running_critical") return "Start the virtual machine first. The install needs it running.";
  if (link?.linkState === "linked" && link.guest) return `This machine already has an EasyRMM agent: ${link.guest.name}.`;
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
    unavailable: (vm: VmRow, device: Device, link?: GuestLink) => installBlock(vm, device, link),
    dialog: InstallDialog,
  },
];
