import type { VmAction, VmDialogProps } from "../vmRegistry";
import { ConfirmedDialog, DeleteDialog, QuickDialog } from "./LifecycleDialogs";
import { LIFECYCLE, offered, type LifecycleDef } from "./menu";

function dialogFor(def: LifecycleDef) {
  if (def.key === "delete") return (p: VmDialogProps) => <DeleteDialog def={def} {...p} />;
  if (def.tier === 1) return (p: VmDialogProps) => <QuickDialog def={def} {...p} />;
  return (p: VmDialogProps) => <ConfirmedDialog def={def} {...p} />;
}

/** The lifecycle's lines of the VM registry (vmRegistry.ts adds them with one spread). */
export const LIFECYCLE_ACTIONS: readonly VmAction[] = LIFECYCLE.map((def) => ({
  key: def.key,
  label: def.label,
  permission: def.permission,
  tone: def.tone,
  tier: def.tier,
  order: def.order,
  bulk: def.bulk,
  when: (vm) => offered(def, vm),
  dialog: dialogFor(def),
}));
