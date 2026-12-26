import { Link } from "react-router";
import type { Asset } from "../../../api/assetTypes";
import { Badge, Card } from "../../../components/ui";
import { formatDate } from "../../../lib/format";
import { assetTitle, warrantyBadge } from "../../assets/assetText";
import { scopePage, useScopeWarranty, WARRANTY_SHOWN, type Scope } from "./data";

/** The warranties ending soonest, then those that ended last; nothing where no asset has either. */
export function WarrantyCard({ scope }: { scope: Scope }) {
  const w = useScopeWarranty(scope);
  if (!w) return null;
  const shown: Asset[] = [...w.expiring.items, ...w.expired.items].slice(0, WARRANTY_SHOWN);
  return (
    <Card
      title="Warranties"
      padded={false}
      actions={
        <Link to={`${scopePage(scope)}?tab=assets`} className="text-xs text-accent hover:underline">
          All assets
        </Link>
      }
    >
      <ul className="divide-y divide-line" aria-label="Warranties ending">
        {shown.map((a) => {
          const badge = warrantyBadge(a.warrantyState);
          return (
            <li key={a.id} className="flex items-center justify-between gap-3 px-4 py-2 text-sm">
              <span className="min-w-0">
                {a.deviceId ? (
                  <Link to={`/devices/${a.deviceId}`} className="block truncate font-medium hover:text-accent">
                    {assetTitle(a)}
                  </Link>
                ) : (
                  <span className="block truncate font-medium">{assetTitle(a)}</span>
                )}
                <span className="block text-xs text-muted">{a.warrantyExpiry && formatDate(a.warrantyExpiry)}</span>
              </span>
              <Badge tone={badge.tone}>{badge.label}</Badge>
            </li>
          );
        })}
      </ul>
    </Card>
  );
}
