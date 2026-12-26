import { useState } from "react";
import { Card, Select } from "../../../../../components/ui";
import type { DirectoryStatus } from "../types";
import { AccountReport } from "./AccountReport";
import { LockoutReport } from "./LockoutReport";
import { LOCKOUTS, REPORTS } from "./reports";

/** The read-only account reports of ADR-0131. Choosing one reads it; nothing here changes the directory by itself. */
export function ReportsSection({ deviceId, status, writable = true }: { deviceId: string; status: DirectoryStatus; writable?: boolean }) {
  const [id, setId] = useState(REPORTS[0]!.id);
  const [days, setDays] = useState<Record<string, number>>({});
  const kind = REPORTS.find((r) => r.id === id)!;
  const chosen = kind.days && (days[id] ?? kind.days.initial);
  return (
    <Card title="Reports">
      <div className="mb-2 flex flex-wrap items-center gap-2">
        <Select aria-label="Report" value={id} onChange={(e) => setId(e.target.value)} className="w-auto">
          {REPORTS.map((r) => (
            <option key={r.id} value={r.id}>
              {r.label}
            </option>
          ))}
        </Select>
        {kind.days && (
          <Select aria-label={kind.days.label} value={chosen} onChange={(e) => setDays({ ...days, [id]: Number(e.target.value) })} className="w-auto">
            {kind.days.choices.map((n) => (
              <option key={n} value={n}>
                {kind.days!.label} {n} day{n === 1 ? "" : "s"}
              </option>
            ))}
          </Select>
        )}
      </div>
      <p className="mb-3 text-xs text-muted">{kind.about}</p>
      {id === LOCKOUTS ? (
        <LockoutReport key={chosen} deviceId={deviceId} status={status} writable={writable} days={chosen!} />
      ) : (
        <AccountReport key={`${id}-${chosen}`} deviceId={deviceId} status={status} writable={writable} kind={kind} days={chosen} />
      )}
    </Card>
  );
}
