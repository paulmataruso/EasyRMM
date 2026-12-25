import { Link } from "react-router";
import { Card } from "../../../components/ui";
import { formatDateTime, formatNumber, formatRelative } from "../../../lib/format";
import { AlertActions, useAlertAction } from "../../alerts/AlertActions";
import { AlertLink } from "../../alerts/alertLink";
import { SeverityBadge, valueText } from "../../alerts/alertText";
import { scopeLink, useScopeAlerts, type Scope } from "./data";

const SHOWN = 5;

/** The scope's most pressing active alerts, critical first and then the newest; nothing where there are none. */
export function AttentionCard({ scope, className }: { scope: Scope; className?: string }) {
  const alerts = useScopeAlerts(scope);
  const actions = useAlertAction();
  if (!alerts.allowed || alerts.items.length === 0) return null;
  const shown = [...alerts.items].sort((a, b) => Number(b.severity === "critical") - Number(a.severity === "critical")).slice(0, SHOWN);
  return (
    <Card
      title="Needs attention"
      className={className}
      padded={false}
      actions={
        <Link to={scopeLink("/alerts", scope)} className="text-xs text-accent hover:underline">
          {alerts.items.length > shown.length ? `All ${formatNumber(alerts.items.length)}${alerts.next ? "+" : ""} alerts` : "Alerts"}
        </Link>
      }
    >
      <ul className="divide-y divide-line" aria-label="Active alerts">
        {shown.map((a) => (
          <li key={a.id} className="flex flex-wrap items-center gap-x-3 gap-y-1.5 px-4 py-2.5 text-sm">
            <SeverityBadge severity={a.severity} />
            <span className="min-w-0 flex-1">
              <AlertLink id={a.id} label={`${a.name} on ${a.deviceName}, details`} title="Show the alert's details" className="font-medium hover:text-accent">
                {a.name}
              </AlertLink>
              <span className="text-muted"> on </span>
              <Link to={`/devices/${a.deviceId}`} className="font-medium break-words hover:text-accent">
                {a.deviceName}
              </Link>
              <span className="block text-xs text-muted">
                <span className="tabular-nums">{valueText(a)}</span> ·{" "}
                <span title={formatDateTime(a.openedAt)}>opened {formatRelative(a.openedAt)}</span>
                {a.status === "acknowledged" && " · acknowledged"}
              </span>
            </span>
            <AlertActions alert={a} actions={actions} />
          </li>
        ))}
      </ul>
    </Card>
  );
}
