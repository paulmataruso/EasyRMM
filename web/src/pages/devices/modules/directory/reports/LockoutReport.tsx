import { Download } from "lucide-react";
import { downloadText } from "../../../../../components/Copy";
import { Alert, Button, InlineError, TableWrap } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import { SkeletonGrid } from "../../skeletons";
import type { DirectoryStatus } from "../types";
import { lockoutCsv } from "./reports";
import { StateBadges } from "./StateBadges";
import type { Lockouts } from "./types";
import { useUserButtons } from "./UserButtons";
import { useReport } from "./useReport";

/** The lockout events in this controller's Security log, saying which controller that is. */
export function LockoutReport({ deviceId, status, writable, days }: { deviceId: string; status: DirectoryStatus; writable: boolean; days: number }) {
  const report = useReport<Lockouts>(deviceId, "lockout_events", { days });
  const users = useUserButtons(deviceId, status, writable, () => void report.load());
  const r = report.result;
  const short = r?.logStartsAt && new Date(r.logStartsAt).getTime() > Date.now() - r.days * 86_400_000;
  return (
    <>
      <InlineError error={report.error} />
      {report.problem && <Alert tone="warn">{report.problem}</Alert>}
      {report.loading && <SkeletonGrid columns={4} rows={5} />}
      {r && (
        <>
          {!r.isPdc && (
            <Alert tone="warn" title="This is not the PDC emulator">
              These lockouts were read from {r.controller}. Some may be missing: open this view on {r.pdcEmulator} to see them all.
            </Alert>
          )}
          <div className="my-2 flex flex-wrap items-center justify-between gap-2">
            <p className="text-xs text-muted">
              Read from {r.controller}
              {r.isPdc ? " (the PDC emulator)" : ""}.{short ? ` Its log goes back only to ${formatDateTime(r.logStartsAt)}.` : ""}
              {r.truncated ? ` The newest ${r.items.length} are shown; there are more.` : ""}
            </p>
            {r.items.length > 0 && (
              <Button
                size="sm"
                icon={<Download className="size-3.5" aria-hidden />}
                onClick={() => downloadText(`lockouts-${status.domain}.csv`, lockoutCsv(r.items, r.controller))}
              >
                Export CSV
              </Button>
            )}
          </div>
          {r.items.length === 0 && <p className="text-sm text-muted">No lockout is recorded in this time.</p>}
          {r.items.length > 0 && (
            <TableWrap>
              <table className="table-base">
                <thead>
                  <tr>
                    <th scope="col">Time</th>
                    <th scope="col">Account</th>
                    <th scope="col">From computer</th>
                    <th scope="col">State now</th>
                    <th scope="col">
                      <span className="sr-only">Actions</span>
                    </th>
                  </tr>
                </thead>
                <tbody>
                  {r.items.map((l, i) => (
                    <tr key={`${l.at}-${l.sam}-${i}`}>
                      <td>{formatDateTime(l.at)}</td>
                      <td className="font-mono text-xs">{l.sam}</td>
                      <td>{l.caller || "Not recorded"}</td>
                      <td>{l.account && <StateBadges u={l.account} />}</td>
                      <td className="text-right">{l.account && users.buttons(l.account)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
          )}
        </>
      )}
      {users.dialogs}
    </>
  );
}
