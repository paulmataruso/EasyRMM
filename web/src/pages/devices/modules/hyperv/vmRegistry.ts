import type { ComponentType } from "react";
import type { Device, Permission } from "../../../../api/types";
import { ACCESS_ACTIONS } from "./access/actions";
import { HYPERV_AREAS } from "./areas";
import { OFFLINE_REASON } from "./core/parts";
import { Summary } from "./core/Summary";
import { LIFECYCLE_ACTIONS } from "./lifecycle/actions";
import { INSTALL_ACTIONS } from "./install/actions";
import { GUEST_LINK_ACTIONS } from "./links/actions";
import type { GuestLink } from "./links/links";
import type { VmDetail, VmRow } from "./types";

// What a person can do with a virtual machine (ADR-0099 section 9). The row's menu, the right-click menu and the
// detail's header all build their items from `vmActions`, so they are the same list. A later package adds one line to
// VM_ACTIONS and its dialog beside its own files.

/** What a dialog of an action gets. */
export interface VmDialogProps {
  device: Device;
  vm: VmRow;
  /** For a bulk action: every selected VM, the first of which is `vm`. */
  vms?: VmRow[];
  onClose: () => void;
}

export interface VmAction {
  key: string;
  label: string;
  /** The permission that offers it; an action the person may not run is not shown. */
  permission: Permission;
  /** A second permission it needs as well (the console needs the remote desktop right and its own). Not allowed: not shown. */
  alsoPermission?: Permission;
  tone?: "danger";
  /** The risk tier (ADR-0076). Tier 2 and 3 are disabled while the computer is offline. */
  tier: 1 | 2 | 3;
  /** Shown only for VMs this says yes to (a state, a generation). Absent means always. */
  when?: (vm: VmRow) => boolean;
  /** Shown but disabled, with the sentence this returns, when the VM or the host cannot do it now (it is off, the agent is too old). */
  unavailable?: (vm: VmRow, device: Device, link?: GuestLink) => string | null;
  /** Started from the row menu of one VM. */
  dialog: ComponentType<VmDialogProps>;
  /** Offered for a selection of VMs as well: tier 1 only, one request per VM, each audited. */
  bulk?: boolean;
  /** Menu order: the lowest first. */
  order: number;
}

/** The registry: each package adds its actions here with one line (lifecycle, then settings and the rest). */
export const VM_ACTIONS: readonly VmAction[] = [
  ...LIFECYCLE_ACTIONS,
  ...ACCESS_ACTIONS,
  ...INSTALL_ACTIONS,
  ...GUEST_LINK_ACTIONS,
  ...HYPERV_AREAS.flatMap((a) => a.vmActions),
];

/** The actions a person may use on a VM. A clustered or incomplete VM is offered only what makes sense for it. */
export function vmActions(vm: VmRow, can: (p: Permission) => boolean, actions: readonly VmAction[] = VM_ACTIONS): VmAction[] {
  return actions
    .filter((a) => can(a.permission) && (!a.alsoPermission || can(a.alsoPermission)) && (a.when ? a.when(vm) : true))
    .slice()
    .sort((x, y) => x.order - y.order);
}

/**
 * Why an action shown in the menu cannot be used now, or null when it can: the host is offline (tier 2 and 3 need it), or the
 * action's own rule says no. The row menu, the right-click menu and the detail's header all ask this one function.
 */
export function actionBlock(a: VmAction, vm: VmRow, device: Device, offline: boolean, link?: GuestLink): string | null {
  if (offline && a.tier > 1) return OFFLINE_REASON;
  return a.unavailable?.(vm, device, link) ?? null;
}

/** The actions that can run on a selection: bulk ones that every selected VM allows. */
export function bulkActions(vms: VmRow[], can: (p: Permission) => boolean, actions: readonly VmAction[] = VM_ACTIONS): VmAction[] {
  const head = vms[0];
  if (!head) return [];
  return vmActions(head, can, actions).filter((a) => a.bulk && vms.every((v) => !a.when || a.when(v)));
}

/** Whether any action a person may use works on a selection, which is what makes the list show its checkboxes. */
export function hasBulkActions(can: (p: Permission) => boolean, actions: readonly VmAction[] = VM_ACTIONS): boolean {
  return actions.some((a) => a.bulk && can(a.permission));
}

/** A button of the VM list's toolbar (New VM, Import): the package that makes the dialog adds the line. */
export interface VmToolbarAction {
  key: string;
  label: string;
  permission: Permission;
  dialog: ComponentType<{ device: Device; onClose: () => void }>;
}

export const VM_TOOLBAR: readonly VmToolbarAction[] = HYPERV_AREAS.flatMap((a) => a.toolbar);

/** One view of a VM's detail page (Summary, Screen, Settings, Checkpoints, Replication). */
export interface VmView {
  id: string;
  label: string;
  permission: Permission;
  component: ComponentType<{ device: Device; vm: VmDetail }>;
}

export const VM_VIEWS: readonly VmView[] = [
  { id: "summary", label: "Summary", permission: "hyperv.view", component: Summary },
  ...HYPERV_AREAS.flatMap((a) => a.views),
];
