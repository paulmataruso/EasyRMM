// The Network Policy Server module's typed results (ADR-0138), as server/internal/winmod/nps names them.

export interface NpsStatus {
  serviceState: string;
  domainJoined: boolean;
  /** Null: the computer could not say. */
  registered: boolean | null;
  auditSuccess: boolean | null;
  auditFailure: boolean | null;
  fileLogging: boolean;
  logFolder: string;
  logNewFile: string;
  discardOnLogFailure: boolean;
  sqlLogging: boolean | null;
}

export interface NpsClient {
  name: string;
  address: string;
  enabled: boolean;
  vendor: string;
  requireAuthenticator: boolean;
}

export interface NpsClientList {
  clients: NpsClient[];
  truncated: boolean;
}

export interface NpsNetworkPolicy {
  name: string;
  order: number;
  enabled: boolean;
  access: "grant" | "deny" | "";
  conditions: string[];
}

export interface NpsRequestPolicy {
  name: string;
  order: number;
  enabled: boolean;
  processing: "windows" | "forward" | "accept" | "";
  serverGroup: string;
  conditions: string[];
}

export interface NpsServerGroup {
  name: string;
  servers: { address: string; authPort: number; accountingPort: number; priority: number; weight: number }[];
}

export interface NpsPolicies {
  networkPolicies: NpsNetworkPolicy[];
  requestPolicies: NpsRequestPolicy[];
  serverGroups: NpsServerGroup[];
  truncated: boolean;
}

export interface NpsDecision {
  time: string;
  granted: boolean;
  user: string;
  client: string;
  clientAddress: string;
  portType: string;
  callingStation: string;
  requestPolicy: string;
  policy: string;
  authType: string;
  reasonCode: number | null;
  reason: string;
}

export interface NpsEvents {
  auditSuccess: boolean | null;
  auditFailure: boolean | null;
  events: NpsDecision[];
}
