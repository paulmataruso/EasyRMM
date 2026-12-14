import { Link } from "react-router";
import { useApi } from "../../../api/hooks";
import type { EncryptionEvent, FleetReport, FleetVolume } from "../../../api/types";
import {
  Badge,
  Card,
  EmptyState,
  ErrorState,
  Spinner,
  TableWrap,
} from "../../../components/ui";
import { formatDateTime, formatRelative } from "../../../lib/format";
import type { LevelTabProps } from "../levelTabs";

/** The query of a selection: the organization, the site or the group the tab is shown for. */
function queryOf(level: LevelTabProps["level"], id: string): Record<string, string> {
  return {
    [level === "organization" ? "organizationId" : level === "site" ? "siteId" : "groupId"]: id,
  };
}

const EVENT_TEXT: Record<EncryptionEvent["event"], string> = {
  appeared: "First reported",
  changed: "Changed",
  rotated: "Recovery key rotated",
  rotation_requested: "Rotation requested",
  removed: "No longer reported",
};

const ESCROW: Record<
  FleetVolume["escrow"],
  { label: string; tone: "ok" | "warn" | "neutral" }
> = {
  escrowed: { label: "Escrowed", tone: "ok" },
  not_escrowed: { label: "Not escrowed", tone: "warn" },
  not_applicable: { label: "Not applicable", tone: "neutral" },
};

/**
 * The "Encryption" tab (ADR-0081, amended 2026-12-12): every encrypted volume of the organization, site or group with
 * its state, method, protectors, whether its recovery key is escrowed and when it was last rotated, and the history of
 * changes. It is what the agents reported and what the escrow rows say; no key is part of it.
 */
export function EncryptionTab({ level, id }: LevelTabProps) {
  const q = queryOf(level, id);
  const report = useApi<FleetReport>("/encryption/report", q, { staleTime: 15_000 });
  const history = useApi<{ events: EncryptionEvent[] }>(
    "/encryption/history",
    { ...q, limit: "50" },
    { staleTime: 15_000 },
  );
  return (
    <div className="flex flex-col gap-4">
      <Card title="Disk encryption" padded={false}>
        {report.isPending ? (
          <div className="p-4">
            <Spinner />
          </div>
        ) : report.isError ? (
          <ErrorState error={report.error} onRetry={() => void report.refetch()} compact />
        ) : report.data.volumes.length === 0 ? (
          <EmptyState title="No volumes reported" compact>
            Volumes appear once an agent with the organization’s escrow key
            finds BitLocker (Windows) or LUKS (Linux) on a disk.
          </EmptyState>
        ) : (
          <>
            <ul
              className="flex flex-wrap gap-x-6 gap-y-1 border-b border-line px-4 py-3 text-sm"
              aria-label="Summary"
            >
              <li>{report.data.summary.encrypted} encrypted</li>
              <li>{report.data.summary.notEncrypted} not encrypted</li>
              <li>{report.data.summary.suspended} suspended</li>
              <li>{report.data.summary.notEscrowed} without an escrowed key</li>
              <li>{report.data.summary.rotationDue} awaiting rotation</li>
            </ul>
            <TableWrap>
              <table className="w-full text-sm">
                <thead>
                  <tr className="border-b border-line text-left text-xs text-muted">
                    <th className="px-4 py-2 font-medium">Computer</th>
                    <th className="px-4 py-2 font-medium">Volume</th>
                    <th className="px-4 py-2 font-medium">State</th>
                    <th className="px-4 py-2 font-medium">Method</th>
                    <th className="px-4 py-2 font-medium">Protectors</th>
                    <th className="px-4 py-2 font-medium">Recovery key</th>
                    <th className="px-4 py-2 font-medium">Last rotation</th>
                  </tr>
                </thead>
                <tbody>
                  {report.data.volumes.map((v) => {
                    const e = ESCROW[v.escrow];
                    return (
                      <tr
                        key={`${v.deviceId}/${v.volumeId}`}
                        className="border-b border-line last:border-0"
                      >
                        <td className="px-4 py-2 align-top">
                          <Link
                            className="font-medium text-fg hover:underline"
                            to={`/devices/${v.deviceId}`}
                          >
                            {v.deviceName}
                          </Link>
                        </td>
                        <td className="px-4 py-2 align-top">
                          {v.mount || "Volume"}
                          <span className="ml-2 text-xs text-muted">
                            {v.kind === "luks" ? "LUKS" : "BitLocker"}
                          </span>
                        </td>
                        <td className="px-4 py-2 align-top">
                          {v.status}
                          {v.protection === "off" && v.status !== "decrypted" && (
                            <Badge tone="warn" title="BitLocker is suspended.">
                              Suspended
                            </Badge>
                          )}
                        </td>
                        <td className="px-4 py-2 align-top text-muted">
                          {v.method || "Not reported"}
                        </td>
                        <td className="px-4 py-2 align-top text-muted">
                          {v.protectors.length > 0
                            ? v.protectors.join(", ")
                            : "None"}
                        </td>
                        <td className="px-4 py-2 align-top">
                          <Badge tone={e.tone} title={v.escrowReason}>
                            {e.label}
                          </Badge>
                          {v.rotationDue && (
                            <Badge tone="info" title="The key will be replaced by a new, verified one.">
                              Rotation due
                            </Badge>
                          )}
                        </td>
                        <td className="px-4 py-2 align-top text-muted">
                          {v.lastRotation ? formatRelative(v.lastRotation) : "Never"}
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </TableWrap>
            {report.data.truncated && (
              <p className="border-t border-line px-4 py-2 text-xs text-muted">
                Only the first 5000 volumes are shown. Narrow the report to a
                site or a group.
              </p>
            )}
          </>
        )}
      </Card>
      <Card title="History" padded={false}>
        {history.isPending ? (
          <div className="p-4">
            <Spinner />
          </div>
        ) : history.isError ? (
          <ErrorState error={history.error} onRetry={() => void history.refetch()} compact />
        ) : history.data.events.length === 0 ? (
          <EmptyState title="Nothing has changed yet" compact>
            Changes to a volume’s state, method or protection, and each
            rotation of a recovery key, are listed here for a year.
          </EmptyState>
        ) : (
          <TableWrap>
            <table className="w-full text-sm">
              <thead>
                <tr className="border-b border-line text-left text-xs text-muted">
                  <th className="px-4 py-2 font-medium">When</th>
                  <th className="px-4 py-2 font-medium">Computer</th>
                  <th className="px-4 py-2 font-medium">Volume</th>
                  <th className="px-4 py-2 font-medium">Event</th>
                </tr>
              </thead>
              <tbody>
                {history.data.events.map((e) => (
                  <tr key={e.id} className="border-b border-line last:border-0">
                    <td className="px-4 py-2 align-top whitespace-nowrap text-muted">
                      {formatDateTime(e.occurredAt)}
                    </td>
                    <td className="px-4 py-2 align-top">{e.deviceName}</td>
                    <td className="px-4 py-2 align-top">{e.mount || e.volumeId}</td>
                    <td className="px-4 py-2 align-top">
                      <span className="font-medium text-fg">{EVENT_TEXT[e.event]}</span>
                      {e.detail && <span className="ml-2 text-muted">{e.detail}</span>}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
    </div>
  );
}
