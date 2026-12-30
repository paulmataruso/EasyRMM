import { createElement } from "react";
import type { HyperVArea } from "../area";
import { ClusterSection } from "./ClusterSection";
import { StopClusteredVmDialog } from "./StopRoleDialog";

const RUNNING = ["running", "paused", "running_critical", "paused_critical"];

/** What the failover cluster package adds to the tab: the Cluster section on a cluster node, and "Stop role" in a running clustered VM's menu. */
export const CLUSTER_AREA: HyperVArea = {
  vmActions: [
    {
      key: "cluster_stop",
      label: "Stop role...",
      permission: "hyperv.operate",
      tier: 2,
      order: 20,
      when: (vm) => vm.clustered && !vm.incomplete && RUNNING.includes(vm.state),
      dialog: (p) => createElement(StopClusteredVmDialog, p),
    },
  ],
  toolbar: [],
  views: [],
  sections: [{ id: "cluster", label: "Cluster", permission: "hyperv.view", component: ClusterSection, when: (status) => status?.cluster.node === true }],
};
