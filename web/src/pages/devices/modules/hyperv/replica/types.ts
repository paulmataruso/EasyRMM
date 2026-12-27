/** What hyperv.replica_status answers (server/internal/winmod/hyperv/replica/types.go). */
export interface ReplicaProtection {
  protected: boolean;
  reasons: string[];
}

export interface ReplicaVmStatus {
  vmId: string;
  name: string;
  state: string;
  mode: string;
  health: string;
  relationship: string;
  primaryServer: string;
  replicaServer: string;
  replicaPort: number;
  authentication: string;
  frequencySeconds: number;
  compression: boolean;
  lastReplication: string;
  pendingBytes: number;
  missedCycles: number;
  /** The table actions that may start now, read on the computer. */
  allowed: string[];
  protection: ReplicaProtection;
  /** Kerberos over HTTP: not encrypted on the network. */
  unencrypted: boolean;
  /** What may keep a copy from starting on another host: "vtpm", "shielded", "secure_boot" (a key protector belongs to the host it was made on). */
  risks: string[];
}

export interface ReplicaHostStatus {
  enabled: boolean;
  authentication: string;
  kerberosPort: number;
  allowAnyServer: boolean;
  firewall: { present: boolean; enabled: boolean };
  authorizations: { primary: string; storage: string; trustGroup: string }[];
  /** The host's own full name, which the server compares with a replica server's name. */
  fqdn: string;
  vms: { id: string; name: string; state: string; mode: string; health: string; power: string }[];
  truncated: boolean;
}

export interface ReplicaStatus {
  scope: "host" | "vm";
  host: ReplicaHostStatus | null;
  vm: ReplicaVmStatus | null;
}

/** What the server adds to a request that sets up replication over Kerberos and HTTP (hyperv.UnencryptedReplicaWarning). */
export const UNENCRYPTED_WARNING = "Replication over Kerberos uses HTTP and is not encrypted on the network.";

/** The table actions (table.go) a person may start from the Replication view. */
export type ReplicaTableAction =
  | "enable"
  | "failover_test_start"
  | "failover_test_stop"
  | "failover_prepare"
  | "failover_cancel"
  | "failover_switch"
  | "failover_unplanned"
  | "failover_complete"
  | "failover_rollback"
  | "reverse"
  | "suspend"
  | "resume"
  | "resync"
  | "remove";

/** What hyperv.replica_recovery_points answers: the points a replica can be failed over to, newest first. */
export interface RecoveryPoints {
  vmId: string;
  mode: string;
  state: string;
  points: { id: string; name: string; type: string; createdAt: string }[];
  truncated: boolean;
}
