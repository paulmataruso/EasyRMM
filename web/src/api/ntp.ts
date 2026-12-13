// Time across the fleet (ADR-0086, amendment 1): the policies, the fleet view and a computer's time page.

export type NtpScope = "organization" | "site" | "group" | "device";

/** How a computer stands against its policy. */
export type NtpStatusKey = "none" | "unknown" | "compliant" | "drift" | "blocked" | "failing";

export interface NtpPolicy {
  id: string;
  scope: NtpScope;
  organizationId: string;
  siteId: string | null;
  groupId: string | null;
  deviceId: string | null;
  /** Names the organization, site, group or computer the policy is for. */
  targetName: string;
  ntpServers: string;
  windowsTimezone: string;
  linuxTimezone: string;
  allowDomain: boolean;
  enabled: boolean;
  updatedBy: string;
  createdAt: string;
  updatedAt: string;
  canEdit: boolean;
}

export interface NtpPolicyInput {
  scope: NtpScope;
  targetId: string;
  ntpServers: string;
  windowsTimezone: string;
  linuxTimezone: string;
  allowDomain: boolean;
  enabled?: boolean;
}

export interface NtpVerdict {
  status: NtpStatusKey;
  needZone: boolean;
  needServers: boolean;
  /** Why the servers differ and the server leaves them: "domain" or "unsupported". */
  skip?: "domain" | "unsupported";
}

export interface NtpComputerState {
  platform: "windows" | "linux";
  known: boolean;
  takenAt: string | null;
  timezone: string;
  servers: string[] | null;
  source: string;
  offsetMs: number | null;
  synchronized: boolean | null;
  service: string;
  guarded: boolean;
  domain: string;
  detail: string;
}

/** The requests the server refused for the computer's clock. `seconds` is the computer's clock minus the server's. */
export interface NtpSkew {
  refusals: number;
  firstAt: string;
  lastAt: string;
  seconds: number;
}

export interface NtpFleetDevice {
  id: string;
  name: string;
  platform: "windows" | "linux";
  siteName: string;
  groupName: string;
  online: boolean;
  /** The scope of the policy that covers the computer; empty for none. */
  policy: NtpScope | "";
  verdict: NtpVerdict;
  state: NtpComputerState;
  skew: NtpSkew | null;
  attempts: number;
  lastApplyAt: string | null;
  note: string;
}

export interface NtpFleet {
  devices: NtpFleetDevice[];
  counts: Partial<Record<NtpStatusKey | "clock_refused", number>>;
  truncated: boolean;
}

export interface NtpDeviceTime extends NtpFleetDevice {
  policyServers: string;
  policyTimezone: string;
  allowDomain: boolean;
}

export interface NtpBulkResult {
  started: number;
  skipped: Record<string, number>;
  computers: number;
}
