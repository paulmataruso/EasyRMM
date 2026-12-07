import type { VmAction, VmDialogProps } from "../vmRegistry";
import { GuestLinkDialog } from "./GuestLinkDialog";

function LinkDialog({ device, vm, onClose }: VmDialogProps) {
  return <GuestLinkDialog target={{ hostId: device.id, hostName: device.name, vmId: vm.id, vmName: vm.name }} onClose={onClose} />;
}

/**
 * The guest link's line of the VM registry (ADR-0099 section 7): one entry for every state of the link (a proposal to answer, a
 * link to end, or nothing proposed yet), so the row menu, the right-click menu and the detail header are the same list. It only
 * changes which computer a VM is said to be, so it is tier 1 and works while the host is offline.
 */
export const GUEST_LINK_ACTIONS: readonly VmAction[] = [
  { key: "guest_link", label: "EasyRMM device…", permission: "hyperv.manage", tier: 1, order: 70, dialog: LinkDialog },
];
