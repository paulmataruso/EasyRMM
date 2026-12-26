// The shapes of ADR-0130's results, as the server's activedirectory package decodes them.
import type { ProtectionLevel } from "../types";

export interface PolicySettings {
  minLength: number;
  complexity: boolean;
  historyCount: number;
  minAgeDays: number;
  /** 0: passwords never expire. */
  maxAgeDays: number;
  reversibleEncryption: boolean;
  /** 0: accounts are never locked out. */
  lockoutThreshold: number;
  /** 0: locked until someone unlocks the account. */
  lockoutDurationMinutes: number;
  lockoutObservationMinutes: number;
}

export interface GroupPolicyNote {
  state: "sets" | "none" | "unknown";
  names: string[];
}

export interface PolicySubject {
  id: string;
  name: string;
  kind: "user" | "group" | "other";
  protection: ProtectionLevel;
  reason: string;
}

export interface FinePolicy extends PolicySettings {
  id: string;
  name: string;
  precedence: number;
  appliesTo: PolicySubject[];
  appliesToTotal: number;
}

export interface Policies {
  domain: string;
  default: PolicySettings;
  groupPolicy: GroupPolicyNote;
  items: FinePolicy[];
  total: number;
}

export interface UserPolicy extends PolicySettings {
  source: "fine_grained" | "default";
  id: string;
  name: string;
  precedence: number;
}

export interface DefaultChanged {
  domain: string;
  before: PolicySettings;
  after: PolicySettings;
  previous: string;
  groupPolicy: GroupPolicyNote;
}
