import { useState } from "react";
import { Link } from "react-router";
import { RotateCcw } from "lucide-react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { ScheduledTask, ScheduledTaskRun } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import {
  Badge,
  Button,
  ErrorState,
  InlineError,
  Spinner,
  TableWrap,
  type Tone,
} from "../../components/ui";
import { formatDateTime, plural } from "../../lib/format";

export const OUTCOME_TONE: Record<string, Tone> = {
  succeeded: "ok",
  partial: "warn",
  failed: "danger",
};
const JOB_TONE: Record<string, Tone> = { succeeded: "ok", canceled: "neutral" };

const OUTCOME_WORDS: Record<string, string> = {
  succeeded: "Every computer finished.",
  partial: "Some computers failed.",
  failed: "No computer finished.",
};

/** The execution report of one run: what each job came to on each computer, and a button to retry only the ones that failed. */
export function RunReportDialog({
  taskId,
  taskName,
  runId,
  canRetry = true,
  onClose,
}: {
  taskId: string;
  taskName: string;
  runId: string;
  canRetry?: boolean;
  onClose: () => void;
}) {
  const toast = useToast();
  const run = useApi<ScheduledTaskRun>(
    `/scheduled-tasks/${taskId}/runs/${runId}`,
  );
  const task = useApi<ScheduledTask>(`/scheduled-tasks/${taskId}`);
  const [reviewing, setReviewing] = useState(false);
  // The script was changed since the task pinned it: a retry must name the version it runs, and pins the task to it.
  const changed = task.data?.scriptChanged ? task.data : null;
  const retry = useApiMutation(
    (acknowledgeScript?: string) =>
      api.post<ScheduledTaskRun>(
        `/scheduled-tasks/${taskId}/runs/${runId}/retry`,
        acknowledgeScript ? { acknowledgeScript } : undefined,
      ),
    {
      invalidate: ["/scheduled-tasks"],
      onSuccess: (r) => {
        toast.success(
          r.state === "skipped"
            ? `The retry was not started:${r.detail}`
            : "Retrying the computers that failed.",
        );
        setReviewing(false);
        onClose();
      },
    },
  );
  const r = run.data;
  const rep = r?.report;
  return (
    <Dialog open onClose={onClose} title={`Report: ${taskName}`} size="lg">
      {run.isPending ? (
        <Spinner />
      ) : run.isError ? (
        <ErrorState
          error={run.error}
          onRetry={() => void run.refetch()}
          compact
        />
      ) : !r ? null : (
        <div className="space-y-3">
          <div className="flex flex-wrap items-center gap-2 text-sm">
            <span>Scheduled for {formatDateTime(r.scheduledFor)}</span>
            <Badge
              tone={
                r.state === "succeeded"
                  ? "ok"
                  : r.state === "failed"
                    ? "danger"
                    : "neutral"
              }
            >
              {r.state}
            </Badge>
            {r.outcome && (
              <Badge tone={OUTCOME_TONE[r.outcome] ?? "neutral"}>
                {r.outcome}
              </Badge>
            )}
            {r.retryOf && <Badge tone="info">A retry</Badge>}
          </div>
          {r.detail && <p className="text-sm text-muted">{r.detail.trim()}</p>}
          {!r.assessedAt && r.jobIds.length > 0 && (
            <p className="text-sm text-muted">
              Some jobs have not ended yet. The report is written when the last
              one does.
            </p>
          )}
          {rep && (
            <>
              <p className="text-sm">
                {OUTCOME_WORDS[r.outcome] ?? ""} {plural(rep.total, "computer")}
                : {rep.succeeded} finished, {rep.failed} failed
                {rep.canceled > 0 ? `, ${rep.canceled} cancelled` : ""}.
              </p>
              {rep.devices.length > 0 && (
                <TableWrap>
                  <table className="table-base">
                    <thead>
                      <tr>
                        <th>Computer</th>
                        <th>Result</th>
                        <th>Detail</th>
                        <th>
                          <span className="sr-only">Job</span>
                        </th>
                      </tr>
                    </thead>
                    <tbody>
                      {rep.devices.map((d) => (
                        <tr key={`${d.jobId}-${d.deviceId}`}>
                          <td>
                            <Link
                              to={`/devices/${d.deviceId}`}
                              className="text-accent hover:underline"
                            >
                              {d.name}
                            </Link>
                          </td>
                          <td>
                            <Badge tone={JOB_TONE[d.status] ?? "danger"}>
                              {d.status.replace("_", " ")}
                            </Badge>
                          </td>
                          <td className="text-xs text-muted">
                            {d.error ||
                              (d.exitCode !== undefined && d.exitCode !== 0
                                ? `Exit code ${d.exitCode}`
                                : "")}
                          </td>
                          <td>
                            <Link
                              to={`/jobs/${d.jobId}`}
                              className="text-accent hover:underline"
                            >
                              Job
                            </Link>
                          </td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </TableWrap>
              )}
              {rep.truncated && (
                <p className="text-xs text-muted">
                  Only the first {rep.devices.length} computers are listed; the
                  counts and the retry cover all of them.
                </p>
              )}
            </>
          )}
          {r.failed > 0 && canRetry && (
            <div className="flex items-center justify-end gap-2">
              {r.retried && (
                <span className="text-sm text-muted">
                  These computers were already retried.
                </span>
              )}
              <Button
                variant="primary"
                disabled={r.retried || !r.assessedAt}
                loading={retry.isPending}
                onClick={() => (changed ? setReviewing(true) : retry.mutate(undefined))}
              >
                <RotateCcw className="size-4" aria-hidden />
                Retry the {plural(r.failed, "computer")} that failed
              </Button>
            </div>
          )}
          {retry.isError && !reviewing && <InlineError error={retry.error} />}
          <ConfirmDialog
            open={reviewing && changed !== null}
            onClose={() => setReviewing(false)}
            onConfirm={() => changed && retry.mutate(changed.scriptCurrentSha256)}
            title="The script has changed"
            confirmLabel="Retry with the current script"
            loading={retry.isPending}
            error={retry.error}
          >
            {changed && (
              <>
                <p>
                  {changed.scriptName || "The script"} is not the version this task was saved with (
                  <code>{changed.scriptSha256.slice(0, 12)}</code>, now{" "}
                  <code>{changed.scriptCurrentSha256.slice(0, 12)}</code>). Review the script in the library first.
                </p>
                <p className="mt-2">
                  Retrying runs the current version on the computers that failed, and the task keeps that version from now on. The
                  audit log records the change.
                </p>
              </>
            )}
          </ConfirmDialog>
        </div>
      )}
    </Dialog>
  );
}
