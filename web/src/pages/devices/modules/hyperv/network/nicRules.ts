import type { VmRow } from "../types";

// What Hyper-V allows of a VM's network adapters, as the dialogs and the menu need it. The server and the script check again.

type Vm = Pick<VmRow, "generation" | "state" | "clustered" | "incomplete">;

export const TURN_OFF_TO_CHANGE = "Turn the VM off to change this";

/** Why an adapter cannot be added to or removed from a VM now, or null. A Generation 2 VM takes one while off or running; a Generation 1 VM only while off. */
export function nicAddBlock(vm: Vm): string | null {
  if (vm.clustered) return "Managed in Failover Cluster Manager";
  if (vm.incomplete) return "The virtual machine is incomplete";
  if (vm.generation === 2) return vm.state === "off" || vm.state === "running" ? null : "Start the VM or turn it off first";
  return vm.state === "off" ? null : TURN_OFF_TO_CHANGE;
}

/** Why an adapter cannot be changed now, or null. Of a clustered VM's adapter only the switch and "protected network" are changed here. */
export function nicChangeBlock(vm: Vm): string | null {
  if (vm.incomplete) return "The virtual machine is incomplete";
  return vm.state === "off" || vm.state === "running" ? null : "Start the VM or turn it off first";
}

/** What is wrong with a VLAN number as typed, or null: a whole number from 1 to 4094. */
export function vlanProblem(text: string): string | null {
  if (!/^\d{1,4}$/.test(text.trim())) return "A VLAN number is 1 to 4094.";
  const n = Number(text.trim());
  return n >= 1 && n <= 4094 ? null : "A VLAN number is 1 to 4094.";
}

/** What is wrong with a static MAC address as typed, or null: twelve hex digits, a unicast address, not all zeros. */
export function macProblem(text: string): string | null {
  const d = text.trim().replace(/[-:]/g, "");
  if (!/^[0-9a-fA-F]{12}$/.test(d)) return "Use twelve hexadecimal digits, such as 00:15:5D:01:02:03.";
  if ((parseInt(d.slice(0, 2), 16) & 1) === 1) return "An address with an odd first byte is a multicast address, which a virtual machine cannot have.";
  if (/^0+$/.test(d)) return "The address must not be all zeros.";
  return null;
}
