import { api } from "../../api/client";
import { useApiMutation, useList } from "../../api/hooks";
import type { AlertSuppression } from "../../api/types";
import { useToast } from "../../components/Toast";
import { Button, Card, InlineError } from "../../components/ui";
import { formatDateTime } from "../../lib/format";

/**
 * The alerts someone suppressed on a device (the Suppress button on an alert): each stays shut until it is allowed again
 * here. Shown only while the device has any, and a failed read shows nothing: the Alerts card is the device's main view.
 */
export function DeviceSuppressionsCard({ deviceId }: { deviceId: string }) {
  const list = useList<AlertSuppression>("/alerts/suppressions", { deviceId });
  const toast = useToast();
  const allow = useApiMutation((s: AlertSuppression) => api.del(`/alerts/suppressions/${s.id}`), {
    invalidate: ["/alerts"],
    onSuccess: () => toast.success("Allowed again. The next check may open this alert."),
  });
  if (list.isError || list.items.length === 0) return null;
  return (
    <Card title="Suppressed alerts" padded={false}>
      <ul className="divide-y divide-line">
        {list.items.map((s) => (
          <li key={s.id} className="flex flex-wrap items-center justify-between gap-2 px-4 py-3">
            <div className="min-w-0">
              <p className="text-sm font-medium break-words">{s.subjectLabel || s.kind}</p>
              <p className="text-xs text-muted">
                {s.createdBy ? `By ${s.createdBy}, ` : ""}
                {formatDateTime(s.createdAt)}
                {s.reason ? `: ${s.reason}` : ""}
              </p>
            </div>
            {s.canManage && (
              <Button size="sm" loading={allow.isPending && allow.variables?.id === s.id} onClick={() => allow.mutate(s)}>
                Allow again
              </Button>
            )}
          </li>
        ))}
      </ul>
      <InlineError error={allow.error} />
    </Card>
  );
}
