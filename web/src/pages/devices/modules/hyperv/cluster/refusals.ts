/** The refusals of the moves of a clustered virtual machine (ADR-0115 section 7) that a node's scripts print. */
export const CLUSTER_REFUSALS: Record<string, string> = {
  cluster_unavailable: "This node cannot work with the cluster now: its Cluster service is not running, or it has no failover cluster PowerShell module.",
  role_not_here: "This node does not own the virtual machine's role now. Read the cluster again and start from the node that owns it.",
  node_not_up: "The other node is down or paused, so nothing is moved to it.",
  cau_running: "A Cluster-Aware Updating run is in progress on this cluster. Wait until it has finished.",
  cau_unknown: "This node cannot say whether a Cluster-Aware Updating run is in progress, so nothing is moved. Check Cluster-Aware Updating on the cluster.",
  node_draining: "A node of this cluster is being drained, by an updating run or a maintenance pause. Wait until the drain has finished.",
  role_stopped:
    "The role is stopped as a whole, so Hyper-V does not list this virtual machine on any node and it cannot be checked. Start it from the Cluster section and move it while it runs, or move it with Failover Cluster Manager.",
  // The node's own message names the adapter and the switch, or the reason the cluster logged: moveText and Start show it.
  protected_network:
    "An adapter is a protected network and its switch is not external on the other node, so the cluster refuses a live migration. Turn off \"Protected network\" for that adapter, or use a quick migration.",
  role_moving: "The cluster is moving or working on this role. Wait until it has finished.",
  role_offline: "This role is stopped already. Use Start role to start the virtual machine.",
  role_start_failed: "The virtual machine did not start. The reason is in the event log of its node (Hyper-V-High-Availability).",
  role_start_pending: "The cluster is still starting this role. Read the cluster again in a moment.",
};
