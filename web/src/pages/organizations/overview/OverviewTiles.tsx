import { Bell, ClipboardCheck, DatabaseBackup, Download, Monitor, ShieldCheck } from "lucide-react";
import type { ReactNode } from "react";
import { Link } from "react-router";
import { StatTile } from "../../../components/ui";
import { formatNumber, plural } from "../../../lib/format";
import { ALERT_LIMIT, scopeLink, scopePage, useScopeAlerts, useScopeBackup, useScopeCompliance, useScopeDevices, useScopePatching, useScopeWarranty, type Scope } from "./data";

/**
 * The summary row of an organization's and a site's Overview. Each tile links to where its detail is. A tile the viewer
 * may not see, or whose feature is not set up or has nothing to count, is not there.
 */
export function OverviewTiles({ scope }: { scope: Scope }) {
  const devices = useScopeDevices(scope);
  const alerts = useScopeAlerts(scope);
  const patching = useScopePatching(scope);
  const compliance = useScopeCompliance(scope);
  const backup = useScopeBackup(scope);
  const warranty = useScopeWarranty(scope);

  const online = devices.items.filter((d) => d.online).length;
  const critical = alerts.items.filter((a) => a.severity === "critical").length;
  const alerted = new Set(alerts.items.map((a) => a.deviceId)).size;
  const summary = compliance.on && compliance.summary && compliance.summary.devices > 0 ? compliance.summary : null;
  const servers = backup?.devices.length ?? 0;

  return (
    <div role="group" aria-label="Summary" className="mb-5 grid grid-cols-[repeat(auto-fit,minmax(9rem,1fr))] gap-3 empty:hidden">
      {devices.allowed && devices.data && (
        <StatTile
          label="Devices"
          value={formatNumber(devices.items.length)}
          icon={<Monitor className="size-4" aria-hidden />}
          hint={devices.items.length === 0 ? "None added yet" : `${formatNumber(online)} online · ${formatNumber(devices.items.length - online)} offline`}
          to={<TileLink to={scopeLink("/devices", scope)}>View devices</TileLink>}
        />
      )}
      {alerts.allowed && alerts.data && (
        <StatTile
          label="Active alerts"
          value={`${formatNumber(alerts.items.length)}${alerts.items.length >= ALERT_LIMIT && alerts.next ? "+" : ""}`}
          icon={<Bell className="size-4" aria-hidden />}
          hint={
            alerts.items.length === 0
              ? "Nothing needs attention"
              : `${critical > 0 ? `${formatNumber(critical)} critical, ` : ""}on ${plural(alerted, "device")}`
          }
          to={<TileLink to={scopeLink("/alerts", scope)}>View alerts</TileLink>}
        />
      )}
      {patching && (
        <StatTile
          label="Patched"
          value={`${Math.floor((patching.upToDate / patching.reporting) * 100)}%`}
          icon={<Download className="size-4" aria-hidden />}
          hint={`${formatNumber(patching.upToDate)} of ${formatNumber(patching.reporting)} up to date`}
          to={<TileLink to={scopeLink("/patching", scope, { tab: "devices" })}>View patching</TileLink>}
        />
      )}
      {summary && (
        <StatTile
          label="Compliance score"
          value={summary.score.percent === null || summary.score.applicableWeight === 0 ? "—" : `${summary.score.percent}%`}
          icon={<ClipboardCheck className="size-4" aria-hidden />}
          hint={`${formatNumber(summary.failingDevices)} of ${plural(summary.devices, "computer")} failing a control`}
          to={<TileLink to={`/organizations/${scope.organizationId}?tab=compliance`}>View results</TileLink>}
        />
      )}
      {backup && servers > 0 && (
        <StatTile
          label="Backups failing"
          value={formatNumber(backup.counts.failed + backup.counts.overdue)}
          icon={<DatabaseBackup className="size-4" aria-hidden />}
          hint={`failed or overdue, of ${plural(servers, "computer")}`}
          to={<TileLink to={scopeLink("/devices", scope, { backup: "attention" })}>View computers</TileLink>}
        />
      )}
      {warranty && (
        <StatTile
          label="Warranties ending"
          value={formatNumber(warranty.expiring.total)}
          icon={<ShieldCheck className="size-4" aria-hidden />}
          hint={`${formatNumber(warranty.expired.total)} already out of warranty`}
          to={<TileLink to={`${scopePage(scope)}?tab=assets&warranty=${warranty.expiring.total > 0 ? "expiring" : "expired"}`}>View assets</TileLink>}
        />
      )}
    </div>
  );
}

function TileLink({ to, children }: { to: string; children: ReactNode }) {
  return (
    <Link to={to} className="text-xs text-accent hover:underline">
      {children}
    </Link>
  );
}
