import { useMemo } from "react";
import { useList } from "../../api/hooks";
import type { Device, InventoryChange, InventoryChangeCategory } from "../../api/types";
import { Badge, Card, EmptyState, ErrorState, Spinner, type Tone } from "../../components/ui";
import { formatDate } from "../../lib/format";

const CATEGORY: Record<InventoryChangeCategory, { label: string; tone: Tone }> = {
  hardware: { label: "Hardware", tone: "info" },
  software: { label: "Software", tone: "neutral" },
  os: { label: "OS", tone: "warn" },
  network: { label: "Network", tone: "ok" },
};

/** One change as a sentence: "RAM changed from 16 GB to 32 GB". */
export function describeChange(c: InventoryChange): string {
  const empty = (v: string | null) => v === null || v === "";
  if (c.category === "software") {
    if (c.oldValue === null) return `${c.field} installed${empty(c.newValue) ? "" : ` (${c.newValue})`}`;
    if (c.newValue === null) return `${c.field} removed${empty(c.oldValue) ? "" : ` (was ${c.oldValue})`}`;
    return `${c.field} updated from ${c.oldValue} to ${c.newValue}`;
  }
  if (c.oldValue === null) return `${c.field} added: ${c.newValue}`;
  if (c.newValue === null) return `${c.field} removed (was ${c.oldValue})`;
  if (empty(c.oldValue)) return `${c.field} set to ${c.newValue}`;
  if (empty(c.newValue)) return `${c.field} cleared (was ${c.oldValue})`;
  return `${c.field} changed from ${c.oldValue} to ${c.newValue}`;
}

/** Groups changes, newest first, by the local day they were seen. */
export function groupByDay(items: InventoryChange[]): { day: string; changes: InventoryChange[] }[] {
  const groups: { day: string; changes: InventoryChange[] }[] = [];
  for (const c of items) {
    const day = formatDate(c.at);
    const last = groups[groups.length - 1];
    if (last && last.day === day) last.changes.push(c);
    else groups.push({ day, changes: [c] });
  }
  return groups;
}

/** What changed in a device's hardware, software, operating system and network, and when. */
export function InventoryHistoryPanel({ device }: { device: Device }) {
  const history = useList<InventoryChange>(`/devices/${device.id}/inventory/history`, { limit: 500 }, { staleTime: 60_000 });
  const groups = useMemo(() => groupByDay(history.items), [history.items]);

  if (history.isPending) return <Spinner />;
  if (history.isError) return <ErrorState error={history.error} onRetry={() => void history.refetch()} />;
  if (groups.length === 0) {
    return (
      <Card title="Inventory history">
        <EmptyState title="No changes recorded yet">Changes to this device's hardware, software, operating system or network show here once its agent reports them.</EmptyState>
      </Card>
    );
  }
  return (
    <Card title="Inventory history">
      <ol className="space-y-5">
        {groups.map((g) => (
          <li key={g.day}>
            <h3 className="mb-2 text-sm font-semibold text-fg">{g.day}</h3>
            <ul className="space-y-1.5 border-l border-border pl-4">
              {g.changes.map((c, i) => (
                <li key={`${c.at}-${c.category}-${c.field}-${i}`} className="flex flex-wrap items-center gap-2 text-sm">
                  <Badge tone={CATEGORY[c.category].tone}>{CATEGORY[c.category].label}</Badge>
                  <span>{describeChange(c)}</span>
                </li>
              ))}
            </ul>
          </li>
        ))}
      </ol>
    </Card>
  );
}
