/** What each refusal code of the Replica scripts says to a person. Codes already in `core/refusals.ts` are not repeated. */
export const REPLICA_REFUSALS: Record<string, string> = {
  replica_state:
    "The replication of this virtual machine is not in a state that allows this. Read it again: the buttons that are offered are the ones that fit its state now.",
  replica_critical: "The replication is in a critical state: the replica is far behind. Fix the replication first.",
  replica_firewall_missing: "This computer has no Windows firewall rule for the Hyper-V Replica HTTP listener, so it cannot receive replicas.",
  replica_port_differs: "Replication is already on with another port. EasyRMM uses port 80. Change the port in Hyper-V Manager first.",
  replica_same_host: "That is this computer. Name the other Hyper-V host.",
  replica_no_test: "There is no test virtual machine to remove on this computer.",
};
