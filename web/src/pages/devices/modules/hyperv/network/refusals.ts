/** What each refusal code of the switch and adapter scripts says to a person. Codes already in `core/refusals.ts` are not repeated. */
export const NETWORK_REFUSALS: Record<string, string> = {
  switch_renamed: "The switch has been renamed since you opened it. The list is read again by itself; try once more.",
  switch_missing: "That virtual switch is not there any more. The list is read again by itself; pick another.",
  switch_in_use: "Virtual machines still have an adapter on this switch. Disconnect them or move them to another switch first, then remove it.",
  external_switch: "External switches are removed in the next release, where they are made safe for the host's own network. Nothing was changed.",
  external_type_change: "External switches are changed in the next release, where they are made safe for the host's own network. Nothing was changed.",
  clustered_host: "This computer is a cluster node, where a switch must have the same name on every node. Change it in Failover Cluster Manager.",
};
