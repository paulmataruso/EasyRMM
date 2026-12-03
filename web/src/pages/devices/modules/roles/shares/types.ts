// The file-sharing module's typed results (ADR-0076, section 6).
export interface SharesStatus {
  serviceState: string;
  shareCount: number;
  userShareCount: number;
  sessionCount: number;
  openFileCount: number;
  smb1Enabled: boolean | null;
  signingRequired: boolean | null;
  encryptionRequired: boolean | null;
}
export interface Share {
  name: string;
  path: string;
  description: string;
  special: boolean;
  protected: boolean;
  scoped: boolean;
  continuouslyAvailable: boolean;
  encrypted: boolean;
  caching: string;
  folderEnumeration: string;
  concurrentUserLimit: number;
}
export interface ShareList {
  shares: Share[];
  truncated: boolean;
}
export interface ShareAccess {
  name: string;
  entries: { account: string; right: string; type: string }[];
}
export interface SmbSession {
  id: string;
  user: string;
  client: string;
  openFiles: number;
  secondsActive: number;
  secondsIdle: number;
}
export interface SessionList {
  sessions: SmbSession[];
  total: number;
}
export interface OpenFile {
  id: string;
  sessionId: string;
  path: string;
  user: string;
  client: string;
  locks: number;
}
export interface OpenFileList {
  files: OpenFile[];
  total: number;
}
export interface NtfsEntry {
  account: string;
  sid: string | null;
  right: string;
  type: string;
  inherited: boolean;
  inheritance: string;
  propagation: string;
}
export interface NtfsAcl {
  path: string;
  share: string;
  owner: string;
  inheritanceBlocked: boolean;
  entries: NtfsEntry[];
}
export interface NtfsPreview {
  path: string;
  items: number;
  atLeast: boolean;
}
export interface Quota {
  path: string;
  sizeBytes: number;
  usageBytes: number;
  percentUsed: number;
  soft: boolean;
  disabled: boolean;
  template: string;
}
export interface QuotaTemplate {
  name: string;
  description: string;
  sizeBytes: number;
  soft: boolean;
}
export interface QuotaTemplates {
  templates: QuotaTemplate[];
}
export interface Quotas {
  quotas: Quota[];
}
