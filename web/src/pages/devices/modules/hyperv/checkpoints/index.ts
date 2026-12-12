import type { HyperVArea } from "../area";
import { CreateCheckpointDialog } from "./dialogs";
import { CheckpointsView } from "./CheckpointsView";

/** WP-CK: what the Checkpoints package adds to the tab (the Checkpoints view and Create checkpoint). The tree's node menu is in `nodeActions.ts`. */
export const CHECKPOINTS_AREA: HyperVArea = {
  vmActions: [
    {
      key: "checkpoint_create",
      label: "Create checkpoint",
      permission: "hyperv.operate",
      tier: 1,
      order: 40,
      // Not offered for a clustered or half-made VM (the script refuses them too).
      when: (vm) => !vm.clustered && !vm.incomplete,
      dialog: CreateCheckpointDialog,
    },
  ],
  toolbar: [],
  views: [{ id: "checkpoints", label: "Checkpoints", permission: "hyperv.view", component: CheckpointsView }],
  sections: [],
};
