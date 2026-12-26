import { useApi, useList } from "../../../api/hooks";
import type { AssetPage } from "../../../api/assetTypes";
import type { AlertEntry, BackupFleet, ComplianceSettings, ComplianceSummary, Device, PatchFleet, PatchStatus, Permission } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";

/** The organization or one of its sites: what an Overview counts. */
export interface Scope {
  organizationId: string;
  siteId?: string;
}

/** The query that narrows a list, and the links to a list page, to the scope. */
export function scopeQuery(s: Scope): { organizationId: string; siteId?: string } {
  return s.siteId ? { organizationId: s.organizationId, siteId: s.siteId } : { organizationId: s.organizationId };
}

/** A list page filtered to the scope. */
export function scopeLink(path: string, s: Scope, more: Record<string, string> = {}): string {
  return `${path}?${new URLSearchParams({ ...more, ...scopeQuery(s) }).toString()}`;
}

/** The scope's own page. */
export const scopePage = (s: Scope) => (s.siteId ? `/sites/${s.siteId}` : `/organizations/${s.organizationId}`);

function useMay(permission: Permission, s: Scope): boolean {
  return useAuth().canAt(permission, s);
}

/** Read once for the tile and the card that share a query, then again every minute. */
const SHARED = { staleTime: 30_000, refetchInterval: 60_000 };

// Each hook below is called by both the summary tiles and a card: they share one request. None sends anything to a
// computer; all of them read what the server has stored.

export function useScopeDevices(s: Scope) {
  const allowed = useMay("device.view", s);
  const q = useList<Device>(allowed ? "/devices" : null, scopeQuery(s), SHARED);
  return { allowed, ...q };
}

/** The most active alerts an Overview reads; more are shown as "100+". */
export const ALERT_LIMIT = 100;

export function useScopeAlerts(s: Scope) {
  const allowed = useMay("alert.view", s);
  const q = useList<AlertEntry>(allowed ? "/alerts" : null, { ...scopeQuery(s), status: "active", limit: ALERT_LIMIT }, SHARED);
  return { allowed, ...q };
}

/** The patching engine's device list for the scope; null data where patching is not set up or not the viewer's to see. */
export function useScopePatching(s: Scope) {
  const mayPatch = useMay("patch.view", s);
  const mayDevices = useMay("device.view", s);
  const allowed = mayPatch && mayDevices;
  const status = useApi<PatchStatus>(allowed ? "/patching" : null, undefined, { staleTime: 60_000 });
  const fleet = useApi<PatchFleet>(allowed && status.data?.configured ? "/patching/devices" : null, scopeQuery(s), { staleTime: 30_000, refetchInterval: 5 * 60_000 });
  const devices = fleet.data?.devices ?? [];
  const reporting = devices.flatMap((d) => (d.endpoint ? [d.endpoint] : []));
  return reporting.length === 0
    ? null
    : {
        devices: devices.length,
        reporting: reporting.length,
        upToDate: reporting.filter((e) => e.complianceStatus === "Compliant").length,
        missing: reporting.filter((e) => e.missingRequiredCount > 0).length,
        failed: reporting.filter((e) => e.failedCount > 0).length,
        restart: reporting.filter((e) => e.rebootPending).length,
        exploited: reporting.filter((e) => e.knownExploitedMissingCount > 0).length,
        notReporting: devices.length - reporting.length,
      };
}

/** The stored compliance results; on is false where the module is off or the viewer may not see it. */
export function useScopeCompliance(s: Scope) {
  const may = useMay("compliance.view", s);
  const settings = useApi<ComplianceSettings>(may ? `/organizations/${s.organizationId}/compliance/settings` : null, undefined, { staleTime: 60_000 });
  const on = may && settings.data?.enabled === true;
  const path = s.siteId ? `/sites/${s.siteId}/compliance/summary` : `/organizations/${s.organizationId}/compliance/summary`;
  const summary = useApi<ComplianceSummary>(on ? path : null, undefined, SHARED);
  return { on, summary: summary.data };
}

export function useScopeBackup(s: Scope) {
  const allowed = useMay("backup.view", s);
  const path = `${scopePage(s)}/backup`;
  const fleet = useApi<BackupFleet>(allowed ? path : null, undefined, SHARED);
  return allowed && fleet.data?.enabled ? fleet.data : null;
}

/** How many warranties each list of the Overview names. */
export const WARRANTY_SHOWN = 4;

/** Warranties that end soon and that have ended; null where there are neither, or the viewer may not see assets. */
export function useScopeWarranty(s: Scope) {
  const allowed = useMay("doc.view", s);
  const path = allowed ? `/organizations/${s.organizationId}/assets` : null;
  const params = (warranty: string, dir: string) => ({ warranty, sort: "warranty_expiry", dir, limit: WARRANTY_SHOWN, ...(s.siteId && { siteId: s.siteId }) });
  const expiring = useApi<AssetPage>(path, params("expiring", "asc"), { staleTime: 60_000 });
  const expired = useApi<AssetPage>(path, params("expired", "desc"), { staleTime: 60_000 });
  if (!expiring.data || !expired.data || expiring.data.total + expired.data.total === 0) return null;
  return { expiring: expiring.data, expired: expired.data };
}
