import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { ScheduledTask, ScheduledTaskPreview } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import {
  Alert,
  Badge,
  Button,
  ErrorState,
  InlineError,
  Spinner,
} from "../../components/ui";
import { plural } from "../../lib/format";
import { describeStep } from "./ScheduledTasksPage";

/** What a task would reach if it fired now: the computers by name, so a server is never restarted unseen. */
export function PreviewDialog({
  task,
  onClose,
  approve = false,
}: {
  task: ScheduledTask;
  onClose: () => void;
  approve?: boolean;
}) {
  const toast = useToast();
  const preview = useApi<ScheduledTaskPreview>(
    `/scheduled-tasks/${task.id}/preview`,
  );
  const act = useApiMutation(
    () => api.post<ScheduledTask>(`/scheduled-tasks/${task.id}/approve`),
    {
      invalidate: ["/scheduled-tasks"],
      onSuccess: () => {
        toast.success(`Approved ${task.name}.`);
        onClose();
      },
    },
  );
  const p = preview.data;
  return (
    <Dialog
      open
      onClose={onClose}
      title={approve ? `Approve ${task.name}` : `Dry run of ${task.name}`}
      size="lg"
    >
      <div className="space-y-3">
        <p className="text-sm">
          <strong>{describeStep(task)}</strong> on the computers below, as saved
          by {task.ownerEmail || "its owner"}. Nothing runs now.
        </p>
        {approve && (
          <Alert tone="warn">
            Approving lets this task run unattended on these computers. If
            anyone changes what it does or which computers it reaches, the
            approval is taken away.
          </Alert>
        )}
        {preview.isPending ? (
          <Spinner />
        ) : preview.isError ? (
          <ErrorState
            error={preview.error}
            onRetry={() => void preview.refetch()}
            compact
          />
        ) : p ? (
          <>
            {p.held && (
              <Alert tone="info">It would not start now: {p.held}</Alert>
            )}
            <p className="text-sm text-muted">
              {plural(p.count, "computer")} would be reached
              {p.offline > 0
                ? `; ${plural(p.offline, "offline computer")} left out`
                : ""}
              .
            </p>
            {p.devices.length > 0 && (
              <ul className="max-h-72 divide-y divide-line overflow-auto rounded-lg border border-line text-sm">
                {p.devices.map((d) => (
                  <li
                    key={d.id}
                    className="flex items-center justify-between px-3 py-1.5"
                  >
                    <span>{d.name}</span>
                    <span className="flex gap-2 text-xs text-muted">
                      {d.platform}
                      <Badge tone={d.online ? "ok" : "neutral"}>
                        {d.online ? "online" : "offline"}
                      </Badge>
                    </span>
                  </li>
                ))}
              </ul>
            )}
            {p.count > p.devices.length && (
              <p className="text-xs text-muted">
                The first {p.devices.length} are listed.
              </p>
            )}
          </>
        ) : null}
        {approve && (
          <div className="flex justify-end gap-2">
            <Button onClick={onClose}>Close</Button>
            <Button
              variant="primary"
              loading={act.isPending}
              disabled={!p}
              onClick={() => act.mutate(undefined)}
            >
              Approve
            </Button>
          </div>
        )}
        {act.isError && <InlineError error={act.error} />}
      </div>
    </Dialog>
  );
}
