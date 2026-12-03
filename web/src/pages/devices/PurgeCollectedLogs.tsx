import { useState } from "react";
import { Trash2 } from "lucide-react";
import { api } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { Device } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button } from "../../components/ui";
import { formatNumber } from "../../lib/format";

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
  if (!canAt("org.manage", { organizationId: device.organizationId, siteId: device.siteId })) return null;
  return (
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
  );
}
