import type { HyperVArea } from "../area";
import { ClusterSection } from "./ClusterSection";

/** W3-8a: what the failover cluster package adds to the tab: the read-only Cluster section, on a cluster node only. */
export const CLUSTER_AREA: HyperVArea = {
  vmActions: [],
  toolbar: [],
  views: [],
  sections: [{ id: "cluster", label: "Cluster", permission: "hyperv.view", component: ClusterSection, when: (status) => status?.cluster.node === true }],
};
