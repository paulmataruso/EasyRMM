// The results of the AD FS module's reads (ADR-0137), as server/internal/winmod/adfs names them.

export interface AdfsNode {
  name: string;
  primary: boolean;
  behaviorLevel: number;
  heartbeat: string | null;
}

export interface AdfsCertificate {
  use: "ssl" | "service_communications" | "token_signing" | "token_decrypting";
  primary: boolean;
  thumbprint: string;
  subject: string;
  expires: string | null;
  newCertificateOn: string | null;
  switchOn: string | null;
}

export interface AdfsStatus {
  serviceState: string;
  account: string;
  accountKind: string;
  serviceName: string;
  displayName: string;
  identifier: string;
  farmRole: string;
  primaryServer: string;
  database: string;
  sqlServer: string;
  behaviorLevel: number | null;
  nodes: AdfsNode[];
  autoRollover: boolean | null;
  generationDays: number | null;
  promotionDays: number | null;
  certificates: AdfsCertificate[];
  notes: string[];
}

export interface AdfsRelyingParty {
  name: string;
  enabled: boolean;
  identifiers: string[];
  monitoring: boolean;
  autoUpdate: boolean;
  metadataUrl: string;
  lastChecked: string | null;
  checkSucceeded: boolean | null;
  conflict: boolean;
  encryptionExpires: string | null;
  signingExpires: string | null;
}

export interface AdfsTrusts {
  relyingParties: AdfsRelyingParty[];
  claimsProviders: { name: string; enabled: boolean }[];
  truncated: boolean;
}

export interface AdfsEvents {
  events: { time: string; id: number; level: "critical" | "error" | "warning"; message: string }[];
}
