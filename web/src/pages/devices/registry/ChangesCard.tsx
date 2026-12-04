import { useState } from "react";
import { History, Trash2, Undo2 } from "lucide-react";
import { useApi } from "../../../api/hooks";
import { errorMessage } from "../../../api/client";
import type { Device, RegistryChangeRow, RegistryResult } from "../../../api/types";
import { ConfirmDialog } from "../../../components/Dialog";
import { Alert, Badge, Button, Card, EmptyState, Spinner, TableWrap } from "../../../components/ui";
import { formatDateTime } from "../../../lib/format";
import { follow, removeChangeData, startUndo } from "./runQuery";
import { outcomeText, rawValue } from "./registryEdit";
import { HIVE_NAMES, typeName, valueData } from "./registryText";
import { Outcome } from "./EditDialog";

const ACTION_TEXT: Record<string, string> = {
  create_key: "Create key",
  set_value: "Set value",
  delete_value: "Delete value",
  delete_key: "Delete key",
  restore_key: "Restore key",
  remove_created_key: "Remove created key",
};

/**
 * The device's registry changes (ADR-0067, Backup and undo): what was changed, by whom, and the result of each item.
 * Undo puts back what a change did from its backup, and expects the state the change left: if the value changed since,
 * the agent says so and "Undo anyway" is offered. Data (before and after) is read only on request, and the read is recorded.
 */
export function ChangesCard({ device, canUndo, canRemoveData = false, refreshKey, onChanged }: { device: Device; canUndo: boolean; canRemoveData?: boolean; refreshKey: number; onChanged: () => void }) {
  const rows = useApi<RegistryChangeRow[]>(`/devices/${device.id}/registry/changes`, { r: refreshKey }, { refetchOnWindowFocus: false });
  const [undo, setUndo] = useState<RegistryChangeRow | null>(null);
  const [anyway, setAnyway] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [outcome, setOutcome] = useState<RegistryResult | null>(null);
  const [data, setData] = useState<{ row: RegistryChangeRow; result: RegistryResult } | null>(null);
  const [removing, setRemoving] = useState<RegistryChangeRow | null>(null);
  const [removeError, setRemoveError] = useState<unknown>(null);
  const [removeBusy, setRemoveBusy] = useState(false);

  const doRemove = async () => {
    if (!removing) return;
    setRemoveBusy(true);
    setRemoveError(null);
    try {
      await removeChangeData(removing.jobId);
      setRemoving(null);
      setData(null);
      void rows.refetch();
    } catch (e) {
      setRemoveError(e);
    } finally {
      setRemoveBusy(false);
    }
  };

  const doUndo = async () => {
    if (!undo) return;
    setBusy(true);
    setError(null);
    try {
      const { result } = await startUndo(undo.runId, { anyway });
      const r = await result;
      setOutcome(r);
      setUndo(null);
      setAnyway(false);
      onChanged();
      void rows.refetch();
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const showData = async (row: RegistryChangeRow) => {
    setError(null);
    try {
      setData({ row, result: await follow(row.runId) });
    } catch (e) {
      setError(errorMessage(e));
    }
  };

  const items = rows.data ?? [];
  const changedSince = outcome?.outcomes?.some((o) => o.code === "changed_since") ?? false;

  return (
    <Card title="Changes" padded={false} actions={<span className="text-xs text-muted">Undo is offered while the change’s data is kept.</span>}>
      {rows.isLoading && <Spinner label="Reading the changes…" className="p-4" />}
      {rows.error && <p className="p-4 text-sm text-danger">{errorMessage(rows.error)}</p>}
      {!rows.isLoading && items.length === 0 && !rows.error && (
        <EmptyState compact title="No changes yet" icon={<History className="size-5" aria-hidden />}>
          Keys and values changed here are listed, with who changed them.
        </EmptyState>
      )}
      {outcome && (
        <div className="p-3">
          <Outcome result={outcome} />
          {changedSince && (
            <p className="mt-2 text-sm text-muted">
              It changed since this change was made. You can undo it anyway: that puts back the old data over whatever is there now.
            </p>
          )}
        </div>
      )}
      {error && (
        <div className="p-3">
          <Alert tone="danger">{error}</Alert>
        </div>
      )}
      {items.length > 0 && (
        <TableWrap>
          <table className="w-full text-left text-sm" aria-label="Registry changes">
            <thead>
              <tr className="text-xs text-muted">
                <th className="px-3 py-1">When</th>
                <th className="py-1 pr-3">By</th>
                <th className="py-1 pr-3">Change</th>
                <th className="py-1 pr-3">Where</th>
                <th className="py-1 pr-3">Result</th>
                <th className="py-1 pr-3" />
              </tr>
            </thead>
            <tbody>
              {items.map((g) => (
                <tr key={g.id} className="border-t border-line align-top">
                  <td className="px-3 py-1 whitespace-nowrap">{formatDateTime(g.at)}</td>
                  <td className="py-1 pr-3">{g.by || "—"}</td>
                  <td className="py-1 pr-3 whitespace-nowrap">
                    {ACTION_TEXT[g.action] ?? g.action}
                    {g.undoesRunId && <span className="ml-1 text-xs text-muted">(an undo)</span>}
                    {g.protected && (
                      <Badge tone="warn" className="ml-1">
                        Protected
                      </Badge>
                    )}
                  </td>
                  <td className="py-1 pr-3 font-mono text-xs break-all">
                    {[HIVE_NAMES[g.hive], ...g.path].join("\\")}
                    {g.valueName !== undefined && <span className="text-fg"> : {g.valueName === "" ? "(Default)" : g.valueName}</span>}
                    <span className="ml-1 text-muted">{g.view === "32" ? "32-bit" : ""}</span>
                  </td>
                  <td className="py-1 pr-3">
                    {g.ok ? (
                      <Badge tone="ok" title={g.message || undefined}>
                        Made
                      </Badge>
                    ) : g.code === "rolled_back" ? (
                      <Badge tone="neutral" title={outcomeText(g)}>
                        Rolled back
                      </Badge>
                    ) : (
                      <Badge tone="danger" title={outcomeText(g)}>
                        {outcomeText(g)}
                      </Badge>
                    )}
                  </td>
                  <td className="py-1 pr-3 whitespace-nowrap">
                    <Button size="sm" onClick={() => void showData(g)}>
                      Data
                    </Button>
                    {canUndo && g.canUndo && (
                      <Button size="sm" className="ml-1" icon={<Undo2 className="size-3.5" aria-hidden />} onClick={() => setUndo(g)}>
                        Undo
                      </Button>
                    )}
                    {canRemoveData && g.dataKept && g.item === 0 && (
                      <Button size="sm" variant="danger-ghost" className="ml-1" icon={<Trash2 className="size-3.5" aria-hidden />} onClick={() => setRemoving(g)}>
                        Remove data
                      </Button>
                    )}
                    {g.undone && <span className="ml-1 text-xs text-muted">Undone</span>}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {data && <ChangeData data={data} onClose={() => setData(null)} />}
      <ConfirmDialog
        open={removing !== null}
        onClose={() => {
          setRemoving(null);
          setRemoveError(null);
        }}
        onConfirm={() => void doRemove()}
        title="Remove this change’s data?"
        confirmLabel="Remove data"
        tone="danger"
        loading={removeBusy}
        error={removeError}
      >
        <p>
          This removes the data of the whole change on {device.name}: what it sent, what the agent kept to undo it, and any masked values. It can no longer be undone from here. The list keeps what was changed and who changed it. Whoever made the change cannot do this: it is for a second administrator, for example when a secret was written by mistake.
        </p>
      </ConfirmDialog>
      <ConfirmDialog
        open={undo !== null}
        onClose={() => {
          setUndo(null);
          setAnyway(false);
        }}
        onConfirm={() => void doUndo()}
        title="Undo this change?"
        confirmLabel={anyway ? "Undo anyway" : "Undo"}
        loading={busy}
        error={error}
      >
        <p>
          On {device.name}, this puts back what was there before: {undo ? `${ACTION_TEXT[undo.action] ?? undo.action}, ${undo.path.join("\\")}` : ""}. It expects the data to still be what that change left; if it is not, nothing is changed and you can undo it anyway.
        </p>
        {changedSince && (
          <label className="mt-2 flex items-center gap-2 text-sm">
            <input type="checkbox" checked={anyway} onChange={(e) => setAnyway(e.target.checked)} /> Undo anyway, even if it changed since
          </label>
        )}
      </ConfirmDialog>
    </Card>
  );
}

/** A change's data, per item: the value before and after. A masked value is shown as masked. */
function ChangeData({ data, onClose }: { data: { row: RegistryChangeRow; result: RegistryResult }; onClose: () => void }) {
  const { row, result } = data;
  const backup = result.backups?.find((b) => b.i === row.item);
  const out = result.outcomes?.find((o) => o.i === row.item);
  const before = backup?.existed && backup.name !== undefined ? rawValue(backup.name, backup.type ?? 0, backup.data, backup.size ?? 0, backup.masked) : null;
  const after = out?.after?.existed && backup?.name !== undefined ? rawValue(backup.name, out.after.type ?? 0, out.after.data, out.after.size ?? 0, out.after.masked) : null;
  return (
    <div className="m-3 rounded-md border border-line p-3 text-sm" role="region" aria-label="Change data">
      <div className="flex items-center justify-between">
        <strong>{ACTION_TEXT[row.action] ?? row.action}</strong>
        <Button size="sm" onClick={onClose}>
          Hide
        </Button>
      </div>
      {before ? (
        <p className="mt-1 font-mono text-xs break-all">
          Before: {typeName(before.type)}, {valueData(before)}
        </p>
      ) : (
        <p className="mt-1 text-xs text-muted">Before: {backup?.tree ? "the key and what was under it (kept for undo)" : "nothing was there"}</p>
      )}
      {after ? (
        <p className="font-mono text-xs break-all">
          After: {typeName(after.type)}, {valueData(after)}
        </p>
      ) : (
        <p className="text-xs text-muted">After: {row.ok ? "it is not there" : "unchanged"}</p>
      )}
    </div>
  );
}
