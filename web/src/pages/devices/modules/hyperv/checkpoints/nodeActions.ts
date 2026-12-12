import type { ComponentType } from "react";
import type { Device, Permission } from "../../../../../api/types";
import { TRANSFER_NODE_ACTIONS } from "../transfer/nodeActions";
import type { VmDetail } from "../types";
import { ApplyCheckpointDialog, DeleteCheckpointDialog, DeleteSubtreeDialog, RenameCheckpointDialog } from "./dialogs";
import { isReplica } from "./text";

// The entries of a checkpoint's own menu (a node of the tree). WP-CK's are Rename, Apply and Delete; other packages add theirs in their own file:
// WP-T adds Export in `transfer/nodeActions.ts`. Entries are ordered by `order`.

/** The node a menu entry works on. `type` and `hasChildren` come from the list; an entry's `when` reads them. */
export interface CheckpointRef {
  id: string;
  name: string;
  type?: string;
  hasChildren?: boolean;
}

export interface CheckpointNodeAction {
  key: string;
  label: string;
  permission: Permission;
  /** The risk tier (ADR-0076). Tier 2 and 3 are disabled while the computer is offline. */
  tier: 1 | 2 | 3;
  /** Menu order: the lowest first. */
  order: number;
  tone?: "danger";
  /** Shown only for nodes this says yes to. Absent means always. */
  when?: (c: CheckpointRef) => boolean;
  dialog: ComponentType<{ device: Device; vm: VmDetail; checkpoint: CheckpointRef; onClose: () => void }>;
}

// A Replica checkpoint belongs to Replica: none of the entries is offered for it.
const own = (c: CheckpointRef) => !isReplica(c.type ?? "");

const OWN_NODE_ACTIONS: readonly CheckpointNodeAction[] = [
  { key: "rename", label: "Rename", permission: "hyperv.operate", tier: 1, order: 10, when: own, dialog: RenameCheckpointDialog },
  { key: "apply", label: "Go back to this checkpoint", permission: "hyperv.destroy", tier: 3, order: 20, tone: "danger", when: own, dialog: ApplyCheckpointDialog },
  {
    key: "delete",
    label: "Delete",
    permission: "hyperv.destroy",
    tier: 3,
    order: 30,
    tone: "danger",
    when: own,
    dialog: DeleteCheckpointDialog,
  },
  {
    key: "delete_subtree",
    label: "Delete with everything after it",
    permission: "hyperv.destroy",
    tier: 3,
    order: 31,
    tone: "danger",
    when: (c) => own(c) && c.hasChildren === true,
    dialog: DeleteSubtreeDialog,
  },
];

export const CHECKPOINT_NODE_ACTIONS: readonly CheckpointNodeAction[] = [...OWN_NODE_ACTIONS, ...TRANSFER_NODE_ACTIONS];
