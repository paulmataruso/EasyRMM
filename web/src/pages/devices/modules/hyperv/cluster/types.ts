// The result of hyperv.cluster_status (ADR-0115 section 7). Null means the node could not say, never zero or no.
export type ClusterRole = ClusterStatus["roles"][number];

export interface ClusterStatus {
  state: "ok" | "not_clustered" | "service_stopped" | "tools_missing";
  localNode: string;
  name: string;
  /** The cluster's own identifier, or "" when the node did not give one. */
  id: string;
  nodes: { name: string; state: string }[];
  volumes: { id: string; name: string; path: string; sizeBytes: number | null; freeBytes: number | null; ownerNode: string; state: string; redirected: boolean | null }[];
  /** stopped: the role was stopped as a whole, so no node lists its machine (not merely turned off). */
  roles: { groupId: string; vmId: string; name: string; ownerNode: string; state: string; stopped?: boolean }[];
  cauRunning: boolean | null;
  truncated: boolean;
}
