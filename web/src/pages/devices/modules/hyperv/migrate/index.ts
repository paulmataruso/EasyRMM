import { createElement } from "react";
import type { HyperVArea } from "../area";
import { MoveWizard } from "./MoveWizard";

/**
 * W3-3b: what the migration package adds to the tab (ADR-0115 section 10): "Move to another host..." in a VM's menu. A clustered VM moves with
 * the cluster's own tools, so it is not offered there; Tasks shows a move's two records and offers Move now and Cancel the move on a waiting
 * receive (tasks/operations.ts).
 */
export const MIGRATE_AREA: HyperVArea = {
  vmActions: [
    {
      key: "move",
      label: "Move to another host...",
      permission: "hyperv.manage",
      tier: 3,
      order: 62,
      when: (vm) => !vm.clustered && !vm.incomplete,
      dialog: (p) => createElement(MoveWizard, p),
    },
  ],
  toolbar: [],
  views: [],
  sections: [],
};
