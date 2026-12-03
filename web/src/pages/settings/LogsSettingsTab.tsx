import { useState } from "react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { LogSettings, LogSettingsValues, LogUsage } from "../../api/types";
import { useToast } from "../../components/Toast";
import { Alert, Button, Card, EmptyState, ErrorState, InlineError, SelectField, Spinner, TableWrap, TextField } from "../../components/ui";
import { formatSize } from "../../lib/format";

const RETENTION = [7, 14, 30, 60, 90, 180, 365];
const MIB = 1 << 20;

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
    <div className="flex flex-col gap-5">
      {platform.data.storeReady === false && (
        <Alert tone="warn" title="The log store is not available">
          Nothing is stored or forwarded until it is. The settings below are kept and apply when it is.
        </Alert>
      )}
      <Card title="Platform">
        <p className="mb-3 text-sm text-muted">What every organization gets unless it has a value of its own below.</p>
        <ValuesForm path="/settings/logs" settings={platform.data} inherits={false} />
      </Card>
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
    </div>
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

function OrganizationRows({ u, editing, onEdit }: { u: LogUsage; editing: boolean; onEdit: (on: boolean) => void }) {
  const e = u.effective;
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
}

const toDraft = (v: LogSettingsValues): Draft => ({
  retention: v.retentionDays === null ? "" : String(v.retentionDays),
  mode: v.mode ?? "",
  device: v.deviceDailyBytes === null ? "" : String(Math.round(v.deviceDailyBytes / MIB)),
  org: v.organizationDailyBytes === null ? "" : String(Math.round(v.organizationDailyBytes / MIB)),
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
      </div>
      {d.mode === "forward" && (
        <Alert tone="warn">With forward only, logs are not searchable here and the device&apos;s Logs tab stays empty. They reach your syslog destinations and are held at most seven days.</Alert>
      )}
      <InlineError error={save.error} fields={["retentionDays", "mode", "deviceDailyBytes", "organizationDailyBytes"]} />
      <div className="flex justify-end gap-2">
        <Button type="submit" variant="primary" loading={save.isPending}>
          Save
        </Button>
      </div>
    </form>
  );
}
