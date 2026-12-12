import type { ComponentType } from "react";
import type { Device, Permission } from "../../../../../api/types";
import { TRANSFER_NODE_ACTIONS } from "../transfer/nodeActions";
import type { VmDetail } from "../types";

// The entries of a checkpoint's own menu (a node of the tree) that packages other than WP-CK fill: WP-T adds Export in `transfer/nodeActions.ts`.
// WP-CK adds its own entries (Apply, Rename, Delete) beside these in its tree, ordered by `order`.

/** The node a menu entry works on. */
export interface CheckpointRef {
  id: string;
  name: string;
}

export interface CheckpointNodeAction {
  key: string;
  label: string;
  permission: Permission;
  /** The risk tier (ADR-0076). Tier 2 and 3 are disabled while the computer is offline. */
  tier: 1 | 2 | 3;
  /** Menu order: the lowest first. */
  order: number;
  dialog: ComponentType<{ device: Device; vm: VmDetail; checkpoint: CheckpointRef; onClose: () => void }>;
}

export const CHECKPOINT_NODE_ACTIONS: readonly CheckpointNodeAction[] = [...TRANSFER_NODE_ACTIONS];
