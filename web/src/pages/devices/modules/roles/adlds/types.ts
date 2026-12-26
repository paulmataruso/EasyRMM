/** adlds.instance_list's result (server/internal/winmod/adlds). */
export interface AdldsInstance {
  name: string;
  serviceState: string;
  serviceAccount: string;
  ldapPort: number;
  sslPort: number;
  dataPath: string;
  dataBytes: number | null;
  logPath: string;
  logBytes: number | null;
  directoryRead: "ok" | "failed" | "skipped";
  partitions: string[];
  replicaRead: "ok" | "unreadable" | "skipped";
  replicas: string[];
  certificate: { state: "present" | "none" | "unknown" | "skipped"; subject: string; expires: string | null };
}

export interface AdldsInstances {
  instances: AdldsInstance[];
  truncated: boolean;
}
