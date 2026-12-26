import { useState } from "react";
import { Download } from "lucide-react";
import { useAuth } from "../../../../../auth/AuthContext";
import { downloadText } from "../../../../../components/Copy";
import { Alert, Badge, Button, InlineError, TableWrap } from "../../../../../components/ui";
import { formatDate } from "../../../../../lib/format";
import { SkeletonGrid } from "../../skeletons";
import { ActionDialog, Done } from "../ActionDialog";
import { AddMemberDialog, DeleteGroupDialog } from "../GroupDialogs";
import type { DirectoryStatus, GroupRow } from "../types";
import { confirmFor, useWinmod } from "../useWinmod";
import { accountCsv, type ReportKind } from "./reports";
import { ProtectionBadge, StateBadges } from "./StateBadges";
import type { Report, ReportRow } from "./types";
import { useUserButtons } from "./UserButtons";
import { useReport } from "./useReport";

/** A list of accounts or groups, a page at a time, with each row's changes on it. */
export function AccountReport({
  deviceId,
  status,
  writable,
  kind,
  days,
}: {
  deviceId: string;
  status: DirectoryStatus;
  writable: boolean;
  kind: ReportKind;
  days?: number;
}) {
  const { can } = useAuth();
  const run = useWinmod(deviceId);
  const report = useReport<Report>(deviceId, "account_report", { report: kind.id, pageSize: 100, ...(days ? { days } : {}) });
  const reload = () => void report.load();
  const users = useUserButtons(deviceId, status, writable, reload);
  const manage = can("ad.manage") && !status.readOnly && writable;
  const [disabling, setDisabling] = useState<ReportRow | null>(null);
  const [adding, setAdding] = useState<GroupRow | null>(null);
  const [deleting, setDeleting] = useState<GroupRow | null>(null);
  const rows = report.result?.items;
  const groups = kind.id === "empty_groups";

  const buttons = (r: ReportRow) => {
    if (r.kind === "user") return users.buttons(r);
    if (!manage) return null;
    if (r.kind === "computer")
      return (
        r.enabled &&
        !r.controller && (
          <Button size="sm" onClick={() => setDisabling(r)}>
            Disable
          </Button>
        )
      );
    if (r.protection === "protected") return null;
    const group: GroupRow = { ...r, scope: "", category: "", description: "" };
    return (
      <span className="inline-flex flex-wrap justify-end gap-1">
        <Button size="sm" onClick={() => setAdding(group)}>
          Add member
        </Button>
        <Button size="sm" variant="danger-ghost" onClick={() => setDeleting(group)}>
          Delete
        </Button>
      </span>
    );
  };

  return (
    <>
      <InlineError error={report.error} />
      {report.problem && <Alert tone="warn">{report.problem}</Alert>}
      {report.loading && <SkeletonGrid columns={4} rows={5} />}
      {rows && rows.length === 0 && <p className="text-sm text-muted">{groups ? "No group matches this report." : "No account matches this report."}</p>}
      {rows && rows.length > 0 && (
        <>
          <div className="mb-2 flex flex-wrap items-center justify-between gap-2">
            <p className="text-xs text-muted">
              {report.result?.next
                ? `The first ${rows.length} are shown and there are more. The export holds only the rows shown.`
                : `${rows.length} found.`}
            </p>
            <Button
              size="sm"
              icon={<Download className="size-3.5" aria-hidden />}
              onClick={() => downloadText(`${kind.id}-${status.domain}.csv`, accountCsv(rows))}
            >
              Export CSV
            </Button>
          </div>
          <TableWrap>
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Name</th>
                  <th scope="col">Sign-in name</th>
                  <th scope="col">{kind.date.label}</th>
                  <th scope="col">State</th>
                  <th scope="col">
                    <span className="sr-only">Actions</span>
                  </th>
                </tr>
              </thead>
              <tbody>
                {rows.map((r) => (
                  <tr key={r.id}>
                    <td>{r.name}</td>
                    <td className="font-mono text-xs">{r.sam}</td>
                    <td>{kind.date.of(r) ? formatDate(kind.date.of(r)) : "Never"}</td>
                    <td>
                      {r.kind === "group" ? (
                        <ProtectionBadge u={r} />
                      ) : (
                        <span className="inline-flex flex-wrap gap-1">
                          <StateBadges u={r} />
                          {r.kind === "computer" && <Badge tone="neutral">{r.controller ? "Domain controller" : "Computer"}</Badge>}
                        </span>
                      )}
                    </td>
                    <td className="text-right">{buttons(r)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        </>
      )}
      {report.result?.next && (
        <Button className="mt-3" size="sm" onClick={() => void report.load(report.result!.next!)} loading={report.busy}>
          Show more
        </Button>
      )}
      {users.dialogs}
      {disabling && (
        <ActionDialog
          open
          title={`Disable ${disabling.name}`}
          description="The computer can no longer sign in to the domain."
          verb="Disable"
          danger
          confirmWord={disabling.sam}
          submit={() => run("computer_disable", { id: disabling.id }, confirmFor("computer_disable", disabling.id))}
          done={() => <Done>The computer account was disabled.</Done>}
          onClose={(c) => {
            setDisabling(null);
            if (c) reload();
          }}
        />
      )}
      <AddMemberDialog
        deviceId={deviceId}
        group={adding}
        onClose={(c) => {
          setAdding(null);
          if (c) reload();
        }}
      />
      <DeleteGroupDialog
        deviceId={deviceId}
        group={deleting}
        recycleBin={status.recycleBinEnabled}
        onClose={(c) => {
          setDeleting(null);
          if (c) reload();
        }}
      />
    </>
  );
}
