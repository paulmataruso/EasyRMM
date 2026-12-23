import { Link } from "react-router";
import { useList } from "../../api/hooks";
import { Card } from "../../components/ui";
import { formatRelative } from "../../lib/format";
import { StateBadge } from "./helpText";
import type { HelpRequest } from "./types";

/** A device's help requests that are not closed (ADR-0121); nothing when there is none. */
export function DeviceHelpRequests({ deviceId }: { deviceId: string }) {
  const q = useList<HelpRequest>("/help-requests", { deviceId }, { refetchInterval: 30_000 });
  if (q.items.length === 0) return null;
  return (
    <Card title="Help requests">
      <ul className="space-y-2 text-sm">
        {q.items.map((r) => (
          <li key={r.id} className="flex items-center gap-2">
            <StateBadge state={r.state} />
            <Link className="min-w-0 truncate text-accent hover:underline" to={`/help-requests?request=${encodeURIComponent(r.id)}`}>
              {r.reference} {r.text.split("\n")[0]}
            </Link>
            <span className="ml-auto shrink-0 text-muted">{formatRelative(r.createdAt)}</span>
          </li>
        ))}
      </ul>
    </Card>
  );
}
