// The TacticalRMM import's API (ADR-0123): the shapes of trmmimportapi, and the calls. TRMM's API key goes in the
// X-TRMM-Key header of the calls that reach TRMM, and nowhere else: never in a body, a URL, a query key or storage.

import { ApiError, errorMessage, request } from "../../../api/client";

export const BASE = "/trmm-imports";
export const KEY_HEADER = "X-TRMM-Key";

export interface ChosenSite {
  id: number;
  name: string;
  clientId: number;
  clientName: string;
  /** The computers picked under the site; without them the whole site is imported. */
  agents?: string[];
}

/** A computer of a TRMM site, as it is picked from. */
export interface SiteComputer {
  agentId: string;
  hostname: string;
  operatingSystem: string;
  platform: string;
  status: string;
  lastSeen: string | null;
  monitoringType: string;
}

export interface TrmmImport {
  id: string;
  address: string;
  certificateSha256: string;
  version: string;
  createdBy: string;
  createdAt: string;
  seen: { clients: number; sites: number; computers: number };
  sites: ChosenSite[];
  sitesChosenAt: string | null;
  previewedAt: string | null;
  importedAt: string | null;
  importCounts: Partial<PlanCounts>;
  activeRunId: string | null;
}

export interface VisibleClient {
  id: number;
  name: string;
  computers: number;
  sites: { id: number; name: string; computers: number; chosen: boolean }[];
}

export interface Visible {
  clients: VisibleClient[];
  clientCount: number;
  siteCount: number;
  computerCount: number;
  notice: string;
}

export type SortName = "can_move" | "already" | "stays" | "offline" | "needs_look";

export interface PlanComputer {
  trmmAgentId: string;
  hostname: string;
  serial: string;
  operatingSystem: string;
  lastSeen: string | null;
  sort: SortName;
  reason: string;
  change: string;
}

/**
 * What the person chose, by TRMM's IDs, as the preview and the import take it: each client's default organization,
 * the existing site a site goes to, or the organization its new site is made in ("new": one named after the client).
 */
export interface Joins {
  organizations: Record<string, string>;
  sites: Record<string, string>;
  newSiteOrganizations: Record<string, string>;
  /** The existing site each picked computer goes to, by agent ID. */
  computers: Record<string, string>;
}

/** A picked computer and where it goes. siteId is null while none is chosen. */
export interface PlanPicked extends PlanComputer {
  trmmClientName: string;
  trmmSiteId: number;
  trmmSiteName: string;
  siteId: string | null;
  siteName: string;
  organizationName: string;
  /** Moved already: it stays in its site. */
  fixed: boolean;
}

export interface PlanSite {
  trmmSiteId: number;
  trmmName: string;
  action: string;
  /** A join the person chose, not a same-name match. */
  chosen: boolean;
  name: string;
  organizationName: string;
  /** Its organization is one this import makes. */
  organizationNew: boolean;
  timezone: string;
  timezoneFrom: string;
  computers: PlanComputer[];
  gone: { expectedComputerId: string; hostname: string }[];
}

export interface PlanOrg {
  trmmClientId: number;
  trmmName: string;
  action: string;
  chosen: boolean;
  name: string;
  /** Whether a site is in this default organization; one no site uses is not made. */
  used: boolean;
  sites: PlanSite[];
}

export interface PlanCounts {
  organizationsCreated: number;
  organizationsJoined: number;
  organizationsLinked: number;
  sitesCreated: number;
  sitesJoined: number;
  sitesLinked: number;
  computers: number;
  computersNew: number;
  computersUpdated: number;
  already: number;
  gone: number;
}

export interface Plan {
  importId: string;
  applied: boolean;
  organizations: PlanOrg[];
  picked: PlanPicked[];
  pickedGone: { expectedComputerId: string; hostname: string }[];
  counts: PlanCounts;
}

export interface Confirmation {
  sentence: string;
  computers: number;
}

export interface Move {
  id: string;
  expectedComputerId: string;
  hostname: string;
  outcome: string;
  reason: string;
  output: string;
  exitCode: number | null;
}

export interface Run {
  id: string;
  state: "running" | "ended";
  endReason: string;
  keyHeld: boolean;
  keyUntil: string | null;
  needsKey: boolean;
  counts: Record<string, number>;
  moves: Move[];
}

export interface ProgressComputer {
  id: string;
  hostname: string;
  serial: string;
  operatingSystem: string;
  trmmStatus: string;
  lastSeen: string | null;
  sort: SortName;
  reason: string;
  state: "waiting" | "moved" | "unreachable" | "cannot_move";
  deviceId: string | null;
  deviceName: string;
  matchedBy: string;
  candidate: { deviceId: string; name: string; reason: string } | null;
  patchedByTrmm: boolean | null;
  patchPolicyReadAt: string | null;
  gone: boolean;
  lastMove: { runId: string; outcome: string; reason: string; at: string } | null;
}

export interface ProgressSite {
  siteId: string;
  name: string;
  organizationName: string;
  counts: { moved: number; waiting: number; unreachable: number; cannotMove: number; patchedByTrmm: number; toConfirm: number; gone: number };
  computers: ProgressComputer[];
  waitingHostnames: string;
}

export interface Progress {
  import: TrmmImport;
  sites: ProgressSite[];
  runs: { id: string; startedAt: string; state: "running" | "ended"; counts: Record<string, number> }[];
}

/** A call that reaches TRMM. A step-up refusal is asked about by the API client, which sends it again, key and all. */
export function keyed<T>(method: "GET" | "POST" | "PUT", path: string, key: string, body?: unknown): Promise<T> {
  return request<T>(method, `${BASE}${path}`, { body, headers: { [KEY_HEADER]: key } });
}

export function isCode(error: unknown, code: string): boolean {
  return error instanceof ApiError && error.code === code;
}

/** The server's refusals in words a person can act on. Most of its messages already are; a few are said better here. */
export function trmmMessage(error: unknown): string {
  if (error instanceof ApiError) {
    if (error.code === "step_up_required") return "Confirm with your second factor, then try again.";
    if (error.code === "trmm_key_refused") return error.field("key") ?? error.message;
    if (error.code === "validation_failed") {
      const fields = Object.values(error.fields);
      if (fields.length > 0) return fields.join(" ");
    }
  }
  return errorMessage(error);
}
