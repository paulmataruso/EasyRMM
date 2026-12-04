import { useState } from "react";
import { Trash2 } from "lucide-react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { Device } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button } from "../../components/ui";
import { formatDateTime, formatNumber } from "../../lib/format";

/** A purge of a moved device's earlier logs that waits seven days (ADR-0060). */
interface ScheduledPurge {
  id: string;
  deviceName: string;
  organizationName: string;
  dueAt: string;
  requestedBy?: string;
  requestedAt?: string;
  readOnly?: boolean;
}

/**
 * Deletes everything the log store holds of this device (ADR-0060): an organization administrator's tool for a
 * computer whose logs must go sooner than retention would remove them. It is audited with the counts.
 */
export function PurgeCollectedLogs({ device, onDone }: { device: Device; onDone: () => void }) {
  const { canAt } = useAuth();
  const toast = useToast();
  const [asking, setAsking] = useState(false);
  const purge = useApiMutation(() => api.del<{ blocks: number; events: number }>(`/devices/${device.id}/logs/purge`), {
    onSuccess: (r) => {
      toast.success(`Deleted ${formatNumber(r.events)} events.`);
      setAsking(false);
      onDone();
    },
  });
  const scheduled = useApi<{ items: ScheduledPurge[] }>(`/logs/scheduled-purges?deviceId=${device.id}`);
  const cancel = useApiMutation((id: string) => api.del<void>(`/logs/scheduled-purges/${id}`), {
    invalidate: ["/logs/scheduled-purges"],
    onSuccess: () => toast.success("The purge is canceled."),
  });
  const waiting = scheduled.data?.items ?? [];
  const manage = canAt("org.manage", { organizationId: device.organizationId, siteId: device.siteId });
  if (!manage && waiting.length === 0) return null;
  return (
    <>
      {waiting.map((p) => (
        <div key={p.id} className="flex flex-wrap items-center gap-2 text-sm" role="status">
          <span>
            Its logs for {p.organizationName} are deleted on {formatDateTime(p.dueAt)}
            {p.requestedBy && ` (asked for by ${p.requestedBy}${p.requestedAt ? ` on ${formatDateTime(p.requestedAt)}` : ""})`}.
          </span>
          {p.readOnly ? (
            <span className="text-xs text-muted">Only someone who manages {p.organizationName} can cancel it.</span>
          ) : (
            <Button size="sm" variant="ghost" loading={cancel.isPending} onClick={() => cancel.mutate(p.id)}>
              Cancel the purge
            </Button>
          )}
        </div>
      ))}
      {manage && (
        <>
          <Button size="sm" variant="ghost" icon={<Trash2 className="size-3.5" aria-hidden />} onClick={() => setAsking(true)}>
            Delete this device&apos;s collected logs
          </Button>
          <ConfirmDialog
            open={asking}
            onClose={() => setAsking(false)}
            onConfirm={() => purge.mutate()}
            title={`Delete the collected logs of ${device.name}?`}
            confirmLabel="Delete"
            loading={purge.isPending}
            error={purge.error}
          >
            Every event the log store holds of this device is deleted now, for everyone. It cannot be undone. Logs the device sends from now on are kept as usual. This is recorded in the audit log.
          </ConfirmDialog>
        </>
      )}
    </>
  );
}
