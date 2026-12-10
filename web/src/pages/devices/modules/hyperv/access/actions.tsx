import type { Device } from "../../../../../api/types";
import type { VmAction } from "../vmRegistry";
import type { VmRow } from "../types";
import { CAPABILITY_RELAY, VM_STATES_ACCEPTED } from "./contract.gen";
import { ConsoleAction, ConsoleAppAction, GuestRdpAction, GuestRdpAppAction } from "./oneClick";
import type { GuestLink } from "../links/links";
import { ACCESS_REFUSALS } from "./refusals";

/** The states a console or guest session is offered in, as the module's VM list writes them (the contract's `vmStates`, in snake case). */
const ACCEPTED = new Set(VM_STATES_ACCEPTED.map((s) => s.replace(/([a-z0-9])([A-Z])/g, "$1_$2").toLowerCase()));

/** Why a session cannot be opened now, or null: the VM is not in a state that has a screen, or the host's agent cannot relay. */
export function accessBlock(vm: Pick<VmRow, "state">, device: Device): string | null {
  if (!ACCEPTED.has(vm.state)) return "Start the virtual machine first. A session needs it running or paused.";
  if (!device.agent?.accepts?.includes(CAPABILITY_RELAY)) return ACCESS_REFUSALS.agent_too_old ?? null;
  return null;
}

/** Remote Desktop is for Windows computers: a VM linked to a computer that is not one has no remote desktop to open. */
export function rdpBlock(vm: Pick<VmRow, "state">, device: Device, link?: GuestLink): string | null {
  if (link?.guest?.platform && link.guest.platform !== "windows") return "Remote Desktop is for Windows computers only.";
  return accessBlock(vm, device);
}

/**
 * The access feature's lines of the VM registry (vmRegistry.ts adds them with one spread). Console and Remote desktop open the
 * session's window at once, with no dialog; the Remote Desktop app, which downloads a `.rdp` file for the operator's own
 * app, is the second line of each. The console needs the remote desktop right and its own right, `hyperv.console`, which a
 * Technician does not have by default: a host's Hyper-V Administrators account reaches every VM. A person who may not
 * open one does not see the line.
 */
export const ACCESS_ACTIONS: readonly VmAction[] = [
  {
    key: "console",
    label: "Console",
    permission: "device.remote_desktop",
    alsoPermission: "hyperv.console",
    tier: 2,
    order: 50,
    when: (vm: VmRow) => !vm.incomplete,
    unavailable: (vm: VmRow, device: Device) => accessBlock(vm, device),
    dialog: ConsoleAction,
  },
  {
    key: "guest_rdp",
    label: "Remote desktop",
    permission: "device.remote_desktop",
    tier: 2,
    order: 51,
    when: (vm: VmRow) => !vm.incomplete,
    unavailable: rdpBlock,
    dialog: GuestRdpAction,
  },
  {
    key: "console_app",
    label: "Console in the Remote Desktop app",
    permission: "device.remote_desktop",
    alsoPermission: "hyperv.console",
    tier: 2,
    order: 52,
    when: (vm: VmRow) => !vm.incomplete,
    unavailable: (vm: VmRow, device: Device) => accessBlock(vm, device),
    dialog: ConsoleAppAction,
  },
  {
    key: "guest_rdp_app",
    label: "Remote desktop in the Remote Desktop app",
    permission: "device.remote_desktop",
    tier: 2,
    order: 53,
    when: (vm: VmRow) => !vm.incomplete,
    unavailable: rdpBlock,
    dialog: GuestRdpAppAction,
  },
];
