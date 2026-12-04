// What an organization's documentation has used against its quota, and the server's against its limit (ADR-0066,
// "Storage"). People who manage platform settings change both here.

import { useEffect, useState, type FormEvent } from "react";
import { HardDrive, Pencil } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { StorageUsage } from "../../api/attachmentTypes";
import { useAuth } from "../../auth/AuthContext";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, Card, ErrorState, InlineError, Spinner, TextField } from "../../components/ui";
import { formatSize } from "../../lib/format";

const GIB = 1024 ** 3;

function Meter({ used, of, label }: { used: number; of: number; label: string }) {
  const pct = of > 0 ? Math.min(100, Math.round((used / of) * 100)) : 100;
  return (
    <div>
      <p className="text-sm">
        {label}: <span className="font-medium">{formatSize(used)}</span> of {formatSize(of)} ({pct}%)
      </p>
      <div role="progressbar" aria-label={label} aria-valuemin={0} aria-valuemax={100} aria-valuenow={pct} className="mt-1 h-2 w-full overflow-hidden rounded bg-surface-2">
        <div className={pct >= 100 ? "h-full bg-danger" : pct >= 80 ? "h-full bg-warn" : "h-full bg-accent"} style={{ width: `${pct}%` }} />
      </div>
    </div>
  );
}

function gib(bytes: number): string {
  return String(Math.round((bytes / GIB) * 100) / 100);
}

function toBytes(text: string): number | null {
  const n = Number(text.trim().replace(",", "."));
  return Number.isFinite(n) && n >= 0 && text.trim() !== "" ? Math.round(n * GIB) : null;
}

export function StorageCard({ organizationId }: { organizationId: string }) {
  const { can } = useAuth();
  const toast = useToast();
  const usage = useApi<StorageUsage>(`/organizations/${organizationId}/documentation/usage`);
  const [editing, setEditing] = useState(false);
  const [quota, setQuota] = useState("");
  const [limit, setLimit] = useState("");
  const u = usage.data;
  useEffect(() => {
    if (editing && u) {
      setQuota(gib(u.quotaBytes));
      setLimit(u.deployment ? gib(u.deployment.limitBytes) : "");
    }
  }, [editing, u]);

  const save = useApiMutation(
    async () => {
      const q = toBytes(quota);
      if (q !== null) await api.put(`/organizations/${organizationId}/documentation/quota`, { quotaBytes: q });
      const l = toBytes(limit);
      if (u?.deployment && l !== null) await api.put("/documentation/storage-limit", { limitBytes: l });
    },
    {
      invalidate: [`/organizations/${organizationId}/documentation/usage`, "/audit"],
      onSuccess: () => {
        toast.success("Storage limits saved.");
        setEditing(false);
      },
    },
  );
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate();
  };
  const manage = can("settings.manage");
  const bad = (t: string) => t.trim() !== "" && toBytes(t) === null;

  return (
    <Card
      title="Storage"
      actions={
        manage &&
        u && (
          <Button size="sm" icon={<Pencil className="size-3.5" aria-hidden />} onClick={() => setEditing(true)}>
            Change limits
          </Button>
        )
      }
    >
      {usage.isPending ? (
        <Spinner />
      ) : usage.isError || !u ? (
        <ErrorState error={usage.error} onRetry={() => void usage.refetch()} compact />
      ) : (
        <div className="flex flex-col gap-4">
          <p className="flex items-center gap-2 text-xs text-muted">
            <HardDrive className="size-4" aria-hidden /> Files, and files in the trash, count until they are deleted for good.
          </p>
          <Meter used={u.usedBytes} of={u.quotaBytes} label="This organization" />
          {u.deployment && <Meter used={u.deployment.usedBytes} of={u.deployment.limitBytes} label="This server, all organizations" />}
          {u.usedBytes >= u.quotaBytes && <p role="alert" className="text-sm text-danger">This organization's storage is full. New files are refused until space is freed or the quota is raised.</p>}
        </div>
      )}
      <Dialog
        open={editing}
        onClose={() => setEditing(false)}
        title="Change storage limits"
        footer={
          <>
            <Button onClick={() => setEditing(false)}>Cancel</Button>
            <Button variant="primary" type="submit" form="storage-form" loading={save.isPending} disabled={bad(quota) || bad(limit)}>
              Save
            </Button>
          </>
        }
      >
        <form id="storage-form" onSubmit={submit} className="flex flex-col gap-3">
          <TextField label="Quota for this organization (GiB)" inputMode="decimal" value={quota} onChange={(e) => setQuota(e.target.value)} error={bad(quota) ? "Enter a number of GiB." : fieldError(save.error, "quotaBytes")} />
          {u?.deployment && <TextField label="Limit for the whole server (GiB)" inputMode="decimal" value={limit} onChange={(e) => setLimit(e.target.value)} error={bad(limit) ? "Enter a number of GiB." : fieldError(save.error, "limitBytes")} />}
          <InlineError error={save.error} fields={["quotaBytes", "limitBytes"]} />
        </form>
      </Dialog>
    </Card>
  );
}
