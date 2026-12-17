import { createElement } from "react";
import type { HyperVArea } from "../area";
import { EnableDialog } from "./ReplicaDialogs";
import { ReplicaSection } from "./ReplicaSection";
import { ReplicationView } from "./ReplicationView";

/**
 * WP-R: what the Hyper-V Replica package adds to the tab: a "Replicate..." entry of a VM's menu (only for a machine that has no replication),
 * the Replication view of a VM's detail page (its health, and the buttons its real state allows), and the Replication section of the host.
 */
export const REPLICA_AREA: HyperVArea = {
  vmActions: [
    {
      key: "replicate",
      label: "Replicate...",
      permission: "hyperv.manage",
      tier: 3,
      order: 70,
      when: (vm) => !vm.clustered && !vm.incomplete && (vm.replicationHealth === "not_applicable" || vm.replicationHealth === ""),
      dialog: (p) => createElement(EnableDialog, { device: p.device, vm: p.vm, onClose: p.onClose }),
    },
  ],
  toolbar: [],
  views: [{ id: "replication", label: "Replication", permission: "hyperv.view", component: ReplicationView }],
  sections: [{ id: "replication", label: "Replication", permission: "hyperv.view", component: ReplicaSection }],
};
