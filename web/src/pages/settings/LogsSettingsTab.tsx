import { useState } from "react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { LogSettings, LogSettingsValues, LogSpace, LogUsage } from "../../api/types";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, Card, EmptyState, ErrorState, InlineError, SelectField, SettingsGrid, SettingsWide, Spinner, TableWrap, TextField } from "../../components/ui";
import { formatNumber, formatSize } from "../../lib/format";

const RETENTION = [7, 14, 30, 60, 90, 180, 365];
const MIB = 1 << 20;
const GIB = 1 << 30;

/**
 * Settings > Log settings (ADR-0060): how long device logs are kept, whether they are kept or only forwarded, and the
 * daily limits, for the platform and for each organization, with what each organization uses of the store. The switches
 * that turn collecting and configuring on are agent settings, on the Agent settings page.
 */
export function LogsSettingsTab() {
  const platform = useApi<LogSettings>("/settings/logs");
  const usage = useApi<{ items: LogUsage[] }>("/logs/usage");
  if (platform.isPending) return <Spinner />;
  if (platform.isError) return <ErrorState error={platform.error} onRetry={() => void platform.refetch()} />;
  return (
    <SettingsGrid>
      {platform.data.storeReady === false && (
        <SettingsWide>
          <Alert tone="warn" title="The log store is not available">
            Nothing is stored or forwarded until it is. The settings below are kept and apply when it is.
          </Alert>
        </SettingsWide>
      )}
      <DiskCard />
      <Card title="Platform">
        <p className="mb-3 text-sm text-muted">What every organization gets unless it has a value of its own below.</p>
        <ValuesForm path="/settings/logs" settings={platform.data} inherits={false} />
      </Card>
      <SettingsWide>
      <Card title="Organizations" padded={false}>
        {usage.isPending ? (
          <Spinner />
        ) : usage.isError ? (
          <div className="p-4">
            <EmptyState compact title="Usage is not available">
              The log store cannot be reached, so what each organization uses is not shown.
            </EmptyState>
          </div>
        ) : (
          <OrganizationsTable items={usage.data.items} />
        )}
      </Card>
      </SettingsWide>
    </SettingsGrid>
  );
}

/** The log store's disk: its size and free space, the floor, the cap, whether ingest is stopped, and the ballast. */
function DiskCard() {
  const space = useApi<LogSpace>("/logs/space");
  if (space.isPending) return null;
  if (space.isError) return null;
  const s = space.data;
  return (
    <Card title="Disk">
      {s.stopped && (
        <Alert tone="danger" title="The log store is not taking logs">
          {s.reason}. Computers keep their logs and send them when there is room again.
        </Alert>
      )}
      {!s.stopped && s.sharePastStart && (
        <Alert tone="warn" title="The store is nearly full">
          Organizations that hold more than their share are refused first, so that one cannot stop the others.
        </Alert>
      )}
      {s.ballast === "missing" && (
        <Alert tone="warn" title="The ballast file is missing">
          It is 2 GiB kept in the logs directory so that PostgreSQL can be started again if the disk fills. Running setup.sh again writes it, when there is room.
        </Alert>
      )}
      <dl className="mt-3 grid grid-cols-2 gap-x-6 gap-y-2 text-sm sm:grid-cols-4">
        <div>
          <dt className="text-xs text-muted">Logs stored</dt>
          <dd>{formatSize(s.storeBytes)}</dd>
        </div>
        {s.measured ? (
          <>
            <div>
              <dt className="text-xs text-muted">Free on the disk</dt>
              <dd>
                {formatSize(s.freeBytes)} of {formatSize(s.totalBytes)}
              </dd>
            </div>
            <div>
              <dt className="text-xs text-muted">Floor</dt>
              <dd>{formatSize(s.floorBytes)}</dd>
            </div>
          </>
        ) : (
          <div className="col-span-2">
            <dt className="text-xs text-muted">Free space</dt>
            <dd className="text-muted">Not measured: the server does not see the logs directory.</dd>
          </div>
        )}
        <div>
          <dt className="text-xs text-muted">Size cap</dt>
          <dd>{s.maxBytes > 0 ? formatSize(s.maxBytes) : "None"}</dd>
        </div>
      </dl>
    </Card>
  );
}

function OrganizationsTable({ items }: { items: LogUsage[] }) {
  const [editing, setEditing] = useState<string | null>(null);
  return (
    <TableWrap className="rounded-none border-0">
      <table className="data-table">
        <thead>
          <tr>
            <th>Organization</th>
            <th>Kept for</th>
            <th>Mode</th>
            <th>Last 24 hours</th>
            <th>Stored</th>
            <th>
              <span className="sr-only">Actions</span>
            </th>
          </tr>
        </thead>
        <tbody>
          {items.map((u) => (
            <OrganizationRows key={u.organizationId} u={u} editing={editing === u.organizationId} onEdit={(on) => setEditing(on ? u.organizationId : null)} />
          ))}
        </tbody>
      </table>
    </TableWrap>
  );
}

/**
 * Logs of an organization the main database does not know: nothing deletes them but their retention and this button,
 * so that a wrong or restored main database never deletes logs by itself (ADR-0060).
 */
function OrphanedRow({ u }: { u: LogUsage }) {
  const toast = useToast();
  const [asking, setAsking] = useState(false);
  const purge = useApiMutation(() => api.del<{ blocks: number; events: number }>(`/logs/orphaned/${u.organizationId}`), {
    invalidate: ["/logs/usage", "/audit"],
    onSuccess: (r) => {
      toast.success(`Deleted ${formatNumber(r.events)} events.`);
      setAsking(false);
    },
  });
  return (
    <tr>
      <td className="font-medium">
        {u.name}
        <span className="block text-xs text-warn">Orphaned: the organization is gone, its logs stay until their retention ends</span>
      </td>
      <td colSpan={2}>Kept by retention</td>
      <td>{formatSize(u.dayBytes)}</td>
      <td>{formatSize(u.totalBytes)}</td>
      <td className="text-right">
        <Button size="sm" onClick={() => setAsking(true)} aria-label={`Delete the orphaned logs of ${u.name}`}>
          Delete logs
        </Button>
        <ConfirmDialog
          open={asking}
          onClose={() => setAsking(false)}
          onConfirm={() => purge.mutate()}
          title="Delete orphaned logs?"
          confirmLabel="Delete"
          loading={purge.isPending}
          error={purge.error}
        >
          Every event the log store holds of this organization is deleted now. It cannot be undone, and it is recorded in the audit log.
        </ConfirmDialog>
      </td>
    </tr>
  );
}

function OrganizationRows({ u, editing, onEdit }: { u: LogUsage; editing: boolean; onEdit: (on: boolean) => void }) {
  const e = u.effective;
  if (u.orphaned) return <OrphanedRow u={u} />;
  return (
    <>
      <tr>
        <td className="font-medium">{u.name}</td>
        <td>{e.mode === "forward" ? "Not kept" : `${e.retentionDays} days`}</td>
        <td>{e.mode === "forward" ? "Forward only" : "Stored"}</td>
        <td>
          {formatSize(u.dayBytes)}
          {e.organizationDailyBytes > 0 && <span className="text-xs text-muted"> of {formatSize(e.organizationDailyBytes)}</span>}
        </td>
        <td>{formatSize(u.totalBytes)}</td>
        <td className="text-right">
          <Button size="sm" onClick={() => onEdit(!editing)} aria-label={`Settings of ${u.name}`}>
            {editing ? "Close" : "Settings"}
          </Button>
        </td>
      </tr>
      {editing && (
        <tr>
          <td colSpan={6}>
            <OrganizationForm id={u.organizationId} onDone={() => onEdit(false)} />
          </td>
        </tr>
      )}
    </>
  );
}

function OrganizationForm({ id, onDone }: { id: string; onDone: () => void }) {
  const path = `/organizations/${id}/log-settings`;
  const s = useApi<LogSettings>(path);
  if (s.isPending) return <Spinner />;
  if (s.isError) return <ErrorState error={s.error} onRetry={() => void s.refetch()} />;
  return <ValuesForm path={path} settings={s.data} inherits onDone={onDone} />;
}

interface Draft {
  retention: string;
  mode: string;
  device: string;
  org: string;
  cap: string;
  share: string;
}

const toDraft = (v: LogSettingsValues): Draft => ({
  retention: v.retentionDays === null ? "" : String(v.retentionDays),
  mode: v.mode ?? "",
  device: v.deviceDailyBytes === null ? "" : String(Math.round(v.deviceDailyBytes / MIB)),
  org: v.organizationDailyBytes === null ? "" : String(Math.round(v.organizationDailyBytes / MIB)),
  cap: v.maxSizeBytes === null ? "" : String(Math.round(v.maxSizeBytes / GIB)),
  share: v.sharePercent === null ? "" : String(v.sharePercent),
});

function ValuesForm({ path, settings, inherits, onDone }: { path: string; settings: LogSettings; inherits: boolean; onDone?: () => void }) {
  const toast = useToast();
  const [d, setD] = useState<Draft>(() => toDraft(settings.set));
  const save = useApiMutation(
    (v: LogSettingsValues) => api.put<LogSettings>(path, v),
    {
      invalidate: [path, "/settings/logs", "/logs/usage", "/audit"],
      onSuccess: () => {
        toast.success("Saved.");
        onDone?.();
      },
    },
  );
  const num = (s: string) => (s.trim() === "" ? null : Number(s) * MIB);
  const submit = () =>
    save.mutate({
      retentionDays: d.retention === "" ? null : Number(d.retention),
      mode: d.mode === "" ? null : (d.mode as "store" | "forward"),
      deviceDailyBytes: num(d.device),
      organizationDailyBytes: num(d.org),
      // The cap is the platform's; an organization's own row never carries one.
      maxSizeBytes: inherits || d.cap.trim() === "" ? null : Number(d.cap) * GIB,
      sharePercent: d.share.trim() === "" ? null : Number(d.share),
    });
  const e = settings.effective;
  const blank = inherits ? "Inherit" : "Default";
  const err = (f: string) => fieldError(save.error, f);
  return (
    <form
      className="space-y-4"
      noValidate
      onSubmit={(ev) => {
        ev.preventDefault();
        submit();
      }}
    >
      <div className="grid grid-cols-1 gap-3 sm:grid-cols-2 xl:grid-cols-4">
        <SelectField
          label="Keep logs for"
          value={d.retention}
          onChange={(ev) => setD({ ...d, retention: ev.target.value })}
          error={err("retentionDays")}
          hint={`In effect: ${e.retentionDays} days, counted from receipt. A longer time applies to logs received from then on.`}
        >
          <option value="">{blank}</option>
          {RETENTION.map((n) => (
            <option key={n} value={n}>
              {n} days
            </option>
          ))}
        </SelectField>
        <SelectField
          label="Mode"
          value={d.mode}
          onChange={(ev) => setD({ ...d, mode: ev.target.value })}
          error={err("mode")}
          hint={e.mode === "forward" ? "In effect: forward only." : "In effect: kept and searchable."}
        >
          <option value="">{blank}</option>
          <option value="store">Keep and forward</option>
          <option value="forward">Forward only, do not keep</option>
        </SelectField>
        <TextField
          label="Most per device a day (MiB)"
          inputMode="numeric"
          value={d.device}
          onChange={(ev) => setD({ ...d, device: ev.target.value.replace(/\D/g, "") })}
          error={err("deviceDailyBytes")}
          hint={`In effect: ${formatSize(e.deviceDailyBytes)} compressed. What a device sends past it is dropped, and counted.`}
        />
        <TextField
          label="Most per organization a day (MiB)"
          inputMode="numeric"
          value={d.org}
          onChange={(ev) => setD({ ...d, org: ev.target.value.replace(/\D/g, "") })}
          error={err("organizationDailyBytes")}
          hint={e.organizationDailyBytes > 0 ? `In effect: ${formatSize(e.organizationDailyBytes)}.` : "In effect: no limit."}
        />
        {!inherits && (
          <TextField
            label="Size cap for the store (GiB)"
            inputMode="numeric"
            value={d.cap}
            onChange={(ev) => setD({ ...d, cap: ev.target.value.replace(/\D/g, "") })}
            error={err("maxSizeBytes")}
            hint={e.maxSizeBytes > 0 ? `In effect: ${formatSize(e.maxSizeBytes)}. Past it, nothing is stored for anyone.` : "In effect: no cap. The free-space floor still applies."}
          />
        )}
        <TextField
          label={inherits ? "Share of the disk (%)" : "Share of the disk for each organization (%)"}
          inputMode="numeric"
          value={d.share}
          onChange={(ev) => setD({ ...d, share: ev.target.value.replace(/\D/g, "") })}
          error={err("sharePercent")}
          hint={
            e.sharePercent > 0
              ? `In effect: ${e.sharePercent}%. Past 90% of the usable disk, an organization over it is refused first.`
              : "In effect: twice its part of all computers. Past 90% of the usable disk, an organization over it is refused first."
          }
        />
      </div>
      {d.mode === "forward" && (
        <Alert tone="warn">With forward only, logs are not searchable here and the device&apos;s Logs tab stays empty. They reach your syslog destinations and are held at most seven days.</Alert>
      )}
      <InlineError error={save.error} fields={["retentionDays", "mode", "deviceDailyBytes", "organizationDailyBytes", "maxSizeBytes", "sharePercent"]} />
      <div className="flex justify-end gap-2">
        <Button type="submit" variant="primary" loading={save.isPending}>
          Save
        </Button>
      </div>
    </form>
  );
}
