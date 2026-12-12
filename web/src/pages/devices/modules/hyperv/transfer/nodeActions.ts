import { createElement } from "react";
import type { CheckpointNodeAction } from "../checkpoints/nodeActions";
import { ExportDialog } from "./ExportDialog";

/** The Export entry of a checkpoint's menu (WP-T). */
export const TRANSFER_NODE_ACTIONS: readonly CheckpointNodeAction[] = [
  {
    key: "export",
    label: "Export...",
    permission: "hyperv.manage",
    tier: 1,
    order: 90,
    dialog: (p) => createElement(ExportDialog, { device: p.device, vm: p.vm, checkpoint: p.checkpoint, onClose: p.onClose }),
  },
];
