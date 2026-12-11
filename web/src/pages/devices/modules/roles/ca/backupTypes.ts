// The shapes of the certificate authority's backups and restores (ADR-0103), as the server's /ca-backups routes send them.
export interface BackupPart {
  name: string;
  kind: string;
  size: number;
  sha256: string;
}
export interface CaBackup {
  id: string;
  organizationId: string;
  siteId: string;
  deviceId: string | null;
  deviceName: string;
  caName: string;
  caThumbprint: string;
  caType: string;
  hostName: string;
  osBuild: string;
  includeKey: boolean;
  keyProvider: string;
  crlNumber: number | null;
  backupTime: string | null;
  status: "running" | "received" | "ready" | "failed";
  reason: string;
  trigger: "scheduled" | "manual";
  parts: BackupPart[] | null;
  size: number;
  structureVerifiedAt: string | null;
  keyVerifiedAt: string | null;
  verifyNote: string;
  startedBy: string;
  createdAt: string;
  completedAt: string | null;
  deviceRemoved: boolean;
  hasPassword: boolean;
}
export interface BackupSchedule {
  kind: "daily" | "weekly" | "monthly" | "interval";
  at?: string;
  days?: number[];
  dayOfMonth?: number;
  everyMinutes?: number;
}
export interface BackupPolicy {
  deviceId: string;
  caName: string;
  enabled: boolean;
  schedule: BackupSchedule;
  includeKey: boolean;
  keepCount: number;
  localCopies: number;
  nextRunAt: string | null;
  lastRunAt: string | null;
  updatedBy: string;
  updatedAt: string;
}
export interface BackupPolicyView {
  policy: BackupPolicy | null;
  serverBytes: number;
  lastBackup: string | null;
  overdue: boolean;
}
export interface RestorePreview {
  backupId: string;
  knownRevocations: number;
  refusals: string[];
  open: boolean;
}
export interface CaRestore {
  id: string;
  backupId: string | null;
  deviceName: string;
  caName: string;
  kind: string;
  status: "running" | "succeeded" | "rolled_back" | "failed";
  reason: string;
  createdBy: string;
  createdAt: string;
  finishedAt: string | null;
}
export interface BackupApproval {
  id: string;
  backupId: string;
  purpose: string;
  requester: string;
  reason: string;
  state: string;
  approver?: string;
  expiresAt: string;
  mine: boolean;
  canDecide: boolean;
  usable: boolean;
}
