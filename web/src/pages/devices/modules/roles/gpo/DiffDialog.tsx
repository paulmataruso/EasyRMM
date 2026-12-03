import { useApi } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Badge, InlineError, Skeleton, TableWrap } from "../../../../../components/ui";
import { useWinmodRead } from "../../winmod";
import { MODULE } from "./gpoText";
import type { DiffResult, PolChange } from "./admx";
import type { GpoBackup } from "./types";

const KIND_TONE = { added: "ok", removed: "danger", changed: "warn" } as const;

function Changes({ title, rows }: { title: string; rows: PolChange[] }) {
  return (
    <section aria-label={title}>
      <h3 className="mb-1 text-sm font-semibold">{title}</h3>
      {rows.length === 0 ? (
        <p className="text-sm text-muted">No registry policy differs.</p>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead><tr><th scope="col">Setting</th><th scope="col">Change</th><th scope="col">Backup</th><th scope="col">Now</th></tr></thead>
            <tbody>
              {rows.map((c) => (
                <tr key={`${c.key}\\${c.valueName}`}>
                  <td>
                    <div className="font-medium">{c.setting || c.valueName}</div>
                    <div className="break-all text-xs text-muted">{c.key}\{c.valueName}</div>
                  </td>
                  <td><Badge tone={KIND_TONE[c.kind]}>{c.kind}</Badge></td>
                  <td className="break-all">{c.before ?? "—"}</td>
                  <td className="break-all">{c.after ?? "—"}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
    </section>
  );
}

/**
 * What differs between a stored backup of a GPO and the GPO as it is now, in registry policy (computer and user), each value named by
 * the template that describes it. The GPO's registry policy is read first, so "now" is current.
 */
export function DiffDialog({ device, backup, onClose }: { device: Device; backup: GpoBackup; onClose: () => void }) {
  const pol = useWinmodRead<unknown>(device.id, `${MODULE}.pol_read`, { id: backup.gpoId });
  const ready = Boolean(pol.data?.data);
  const diff = useApi<DiffResult>(ready ? `/devices/${device.id}/gpo/diff` : null, { gpoId: backup.gpoId, backupId: backup.id, at: pol.data?.finishedAt ?? "" });
  return (
    <Dialog open onClose={onClose} title={`${backup.gpoName}: backup against now`} description="Registry policy only. Security settings, scripts and the rest are not compared here." size="lg">
      <div className="flex flex-col gap-3">
        <InlineError error={pol.error ?? diff.error} />
        {pol.data?.failure && <Alert tone="warn">{pol.data.failure.message}</Alert>}
        {!diff.data && !diff.error && !pol.data?.failure && <Skeleton className="h-32 w-full" />}
        {diff.data && (
          <>
            <Changes title="Computer configuration" rows={diff.data.computer} />
            <Changes title="User configuration" rows={diff.data.user} />
          </>
        )}
      </div>
    </Dialog>
  );
}
