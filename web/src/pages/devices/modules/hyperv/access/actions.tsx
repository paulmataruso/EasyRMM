import type { Device } from "../../../../../api/types";
import type { VmAction } from "../vmRegistry";
import type { VmRow } from "../types";
import { readModule } from "../../winmod";
import { CAPABILITY_RELAY, type ConsoleInfoResult, VM_STATES_ACCEPTED } from "./contract.gen";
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
 * Warms the host's console facts for a VM the operator is about to act on, so the first VM Console or RDP open is as fast as a
 * reopen. The host read is the slow step (a fresh PowerShell on the host, ~15 s cold); starting it when the operator opens the
 * VM's menu or detail page — seconds before they click — spends that wait on their own browsing. Best-effort and side-effect
 * free: the server coalesces reads, so a click during this prefetch rides the same one read rather than starting a second, and
 * the warmed facts are the same ones the open would read (the 2-minute reuse window, maxAgeSeconds 120). A VM that cannot open a
 * session, or an offline host, is skipped; a failure is ignored. The caller checks the viewer may open a session.
 */
export function prefetchConsoleInfo(device: Device, vm: Pick<VmRow, "id" | "state">): void {
  if (accessBlock(vm, device) !== null) return;
  void readModule<ConsoleInfoResult>(device.id, "hyperv.console_info", { vmId: vm.id }, { maxAgeSeconds: 120 }).catch(() => undefined);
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
    label: "Hyper-V VM Console",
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
    label: "Hyper-V Guest RDP",
    permission: "device.remote_desktop",
    tier: 2,
    order: 51,
    when: (vm: VmRow) => !vm.incomplete,
    unavailable: rdpBlock,
    dialog: GuestRdpAction,
  },
  {
    key: "console_app",
    label: "Hyper-V VM Console (.RDP File)",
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
    label: "Hyper-V Guest RDP (.RDP File)",
    permission: "device.remote_desktop",
    tier: 2,
    order: 53,
    when: (vm: VmRow) => !vm.incomplete,
    unavailable: rdpBlock,
    dialog: GuestRdpAppAction,
  },
];
