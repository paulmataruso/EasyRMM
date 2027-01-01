import { Link } from "react-router";
import { useList } from "../../api/hooks";
import type { Device, DeviceSoftwarePolicy } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Badge, Card } from "../../components/ui";
import { formatRelative } from "../../lib/format";
import { actionLabel, sourceLabel, STATUS_TEXT } from "./softwareCatalogText";

/** The software policies that cover a device and where it stands against each (ADR-0028). Nothing shows when none apply. */
export function DeviceSoftwarePolicies({ device }: { device: Device }) {
  const { can, canAt } = useAuth();
  const policies = useList<DeviceSoftwarePolicy>(`/software/devices/${device.id}/policies`, undefined, { enabled: can("software.view"), staleTime: 30_000 });
  if (policies.items.length === 0) return null;
  return (
    <Card title="Software policies" className="mb-4">
      <ul className="divide-y divide-line text-sm">
        {policies.items.map((p) => {
          const s = STATUS_TEXT[p.status];
          return (
            <li key={p.policyId} className="flex flex-wrap items-center justify-between gap-2 py-2">
              <div>
                <span className="font-medium text-fg">
                  {actionLabel(p.action)} {p.entryName}
                </span>
                <span className="ml-2 text-xs text-muted">
                  {p.identifier} · {sourceLabel(p.source)}
                </span>
              </div>
              <div className="flex items-center gap-2">
                {p.lastAppliedAt && <span className="text-xs text-muted">applied {formatRelative(p.lastAppliedAt)}</span>}
                <Badge tone={s.tone}>{s.label}</Badge>
              </div>
              {p.note && <p className="basis-full text-xs text-muted">{p.note}</p>}
            </li>
          );
        })}
      </ul>
      {can("software.manage") && (
        <p className="mt-2 text-xs text-muted">
          <Link className="text-accent hover:underline" to={
              // Someone who manages software at one site only has no organization page tab to go to.
              canAt("software.manage", { organizationId: device.organizationId })
                ? `/organizations/${device.organizationId}?tab=software`
                : `/sites/${device.siteId}?tab=software`
            }>
            Manage policies
          </Link>
        </p>
      )}
    </Card>
  );
}
