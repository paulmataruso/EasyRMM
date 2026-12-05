import type { Permission } from "../../../../../api/types";
import type { VmRow } from "../types";

// The lifecycle's menu (ADR-0099 sections 4 and 5.2) as data: which action is offered for which state, at which tier. The
// row menu, the right-click menu and the detail header build their items from this one list, through the registry.

export interface LifecycleDef {
  key: string;
  /** The server action, as "hyperv.<name>". */
  action: string;
  label: string;
  permission: Permission;
  tier: 1 | 2 | 3;
  order: number;
  tone?: "danger";
  /** Offered for a selection of VMs as well. Tier 1 only. */
  bulk?: boolean;
  /** The states it is offered in (the VMState enum in snake case). */
  states: string[];
}

export const LIFECYCLE: readonly LifecycleDef[] = [
  { key: "start", action: "hyperv.vm_start", label: "Start", permission: "hyperv.operate", tier: 1, order: 10, bulk: true, states: ["off", "saved"] },
  { key: "resume", action: "hyperv.vm_resume", label: "Resume", permission: "hyperv.operate", tier: 1, order: 11, bulk: true, states: ["paused"] },
  { key: "pause", action: "hyperv.vm_pause", label: "Pause", permission: "hyperv.operate", tier: 1, order: 12, bulk: true, states: ["running"] },
  { key: "save", action: "hyperv.vm_save", label: "Save state", permission: "hyperv.operate", tier: 1, order: 13, bulk: true, states: ["running", "paused"] },
  { key: "shutdown", action: "hyperv.vm_shutdown", label: "Shut down", permission: "hyperv.operate", tier: 2, order: 20, states: ["running"] },
  { key: "restart", action: "hyperv.vm_restart", label: "Restart", permission: "hyperv.operate", tier: 2, order: 21, states: ["running"] },
  { key: "turn_off", action: "hyperv.vm_turn_off", label: "Turn off", permission: "hyperv.operate", tier: 3, order: 30, tone: "danger", states: ["running", "paused", "running_critical", "paused_critical"] },
  { key: "reset", action: "hyperv.vm_reset", label: "Reset", permission: "hyperv.operate", tier: 3, order: 31, tone: "danger", states: ["running", "running_critical"] },
  { key: "delete", action: "hyperv.vm_delete", label: "Delete", permission: "hyperv.destroy", tier: 3, order: 90, tone: "danger", states: ["off"] },
];

/**
 * Whether a VM is offered an action. A clustered VM is offered none (Failover Cluster Manager owns it). A VM that creation
 * left half-made is offered only Delete, once it is off. Bulk actions are tier 1 only.
 */
export function offered(def: LifecycleDef, vm: Pick<VmRow, "state" | "clustered" | "incomplete">): boolean {
  if (vm.clustered) return false;
  if (vm.incomplete) return def.key === "delete" && vm.state === "off";
  return def.states.includes(vm.state);
}
