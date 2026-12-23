import type { Permission } from "../../../../../api/types";
import { MoveDiskDialog } from "../transfer/MoveDiskDialog";
import { CompactDialog, CopyDialog, DeleteDiskDialog, DetachDialog, MergeDialog, ResizeDialog } from "./DiskDialogs";
import { usedBy, type DiskAction, type DiskTarget } from "./disks";

// What a person can do with a disk file (WP-ST). The Disks section's row menu and right-click menu and a VM's Disks card build their items
// from this one list, so a disk has the same actions wherever it is shown. The rules below mirror what the scripts refuse, to say why early;
// the host decides again.

const isDisk = (t: DiskTarget) => t.disk.kind === "vhd" || t.disk.kind === "vhdx";
const kinds = (t: DiskTarget) => t.disk.users.map((u) => u.kind);
/** Used by anything at all: the reason, or null. A disk that a VM's own card shows is used by that VM, so those actions say so there. */
const busy = (t: DiskTarget) => usedBy(t.disk.users);
/** A disk a running VM may keep open for a resize (a .vhdx), or a checkpoint or chain that forbids one. */
const noResize = (t: DiskTarget) => {
  const k = kinds(t);
  if (k.includes("checkpoint")) return "Used by a checkpoint";
  if (k.some((x) => x === "parent" || x === "child")) return "Another disk depends on it as its parent";
  if (k.includes("dvd")) return "Inserted in a DVD drive";
  return null;
};

const base = (key: string, label: string, permission: Permission, tier: 1 | 2 | 3, order: number): Pick<DiskAction, "key" | "label" | "permission" | "tier" | "order"> => ({ key, label, permission, tier, order });

/** Every disk action, in menu order. `when` says whether the action applies to the file; `unavailable` why it cannot be used now. */
export const DISK_ACTIONS: readonly DiskAction[] = [
  { ...base("detach", "Detach from the virtual machine", "hyperv.manage", 2, 10), when: (t) => t.drive !== undefined, dialog: DetachDialog },
  { ...base("move", "Move disk…", "hyperv.manage", 2, 15), when: (t) => t.drive !== undefined && isDisk(t) && t.disk.readable, dialog: MoveDiskDialog },
  { ...base("copy", "Copy…", "hyperv.manage", 1, 20), when: (t) => isDisk(t) && t.disk.readable && t.disk.type !== "differencing", dialog: (p) => <CopyDialog {...p} convert={false} /> },
  { ...base("convert", "Convert…", "hyperv.manage", 1, 30), when: (t) => isDisk(t) && t.disk.readable, dialog: (p) => <CopyDialog {...p} convert /> },
  { ...base("expand", "Make larger…", "hyperv.manage", 2, 40), when: (t) => isDisk(t) && t.disk.readable, unavailable: noResize, dialog: (p) => <ResizeDialog {...p} shrink={false} /> },
  {
    ...base("shrink", "Make smaller…", "hyperv.destroy", 3, 50),
    tone: "danger",
    when: (t) => t.disk.kind === "vhdx" && t.disk.readable,
    unavailable: (t) => busy(t),
    dialog: (p) => <ResizeDialog {...p} shrink />,
  },
  {
    ...base("compact", "Compact…", "hyperv.manage", 1, 60),
    when: (t) => isDisk(t) && (t.disk.type === "dynamic" || t.disk.type === "differencing"),
    unavailable: (t) => busy(t),
    dialog: CompactDialog,
  },
  {
    ...base("merge", "Merge into parent…", "hyperv.destroy", 3, 70),
    tone: "danger",
    when: (t) => isDisk(t) && t.disk.type === "differencing",
    unavailable: (t) => busy(t),
    dialog: MergeDialog,
  },
  {
    ...base("delete", "Delete…", "hyperv.destroy", 3, 90),
    tone: "danger",
    // A checkpoint's .avhdx belongs to its checkpoint and is never deleted here.
    when: (t) => (isDisk(t) || t.disk.kind === "iso") && t.drive === undefined,
    unavailable: (t) => busy(t),
    dialog: DeleteDiskDialog,
  },
];

/** The actions a person may use on a target. */
export function diskActions(target: DiskTarget, can: (p: Permission) => boolean, actions: readonly DiskAction[] = DISK_ACTIONS): DiskAction[] {
  return actions
    .filter((a) => can(a.permission) && a.when(target))
    .slice()
    .sort((x, y) => x.order - y.order);
}

/** Why an action shown cannot be used now, or null: the computer is offline (tier 2 and 3), or the disk is in use. */
export function diskBlock(a: DiskAction, target: DiskTarget, offline: boolean, offlineReason: string): string | null {
  if (offline && a.tier > 1) return offlineReason;
  return a.unavailable?.(target) ?? null;
}
