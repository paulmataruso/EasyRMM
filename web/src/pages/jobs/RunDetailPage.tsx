import { useState } from "react";
import { Link, useParams } from "react-router";
import { CircleStop, Trash2 } from "lucide-react";
import { api } from "../../api/client";
import { DownloadButton } from "../../components/DownloadButton";
import { useApi, useApiMutation } from "../../api/hooks";
import type { JobRun, RunStatus } from "../../api/types";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, Card, ErrorState, KeyValueList, PageHeader, Spinner } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { RunStatusBadge } from "../scripts/parts";
import { formatElapsed, HELD_SENT_TEXT, HELD_TEXT, isOpen, programNote, programText, runElapsed } from "../scripts/scriptText";
import { hasOutput, outputDownload, RunOutput } from "./RunOutput";

const ERROR_TONE: Partial<Record<RunStatus, "danger" | "warn" | "info">> = {
  failed: "danger",
  timed_out: "warn",
  lost: "warn",
  expired: "warn",
  canceled: "info",
};

/** What is happening with a run, in a sentence, while it has not finished. */
function waitingFor(r: JobRun): string | null {
  if (r.status === "queued" && r.held) return `${HELD_TEXT[r.held]} It is waited for until ${formatDateTime(r.expiresAt)}.`;
  if (r.status === "queued") return `Waiting for ${r.deviceName} to pick it up. Offline devices are waited for until ${formatDateTime(r.expiresAt)}.`;
  if (r.status === "sent" && r.held) return `${HELD_SENT_TEXT[r.held]} It is waited for until ${formatDateTime(r.expiresAt)}.`;
  if (r.status === "sent") return `${r.deviceName} has the script and is about to start it.`;
  if (r.status === "running") {
    return r.cancelRequested
      ? `Stopping: ${r.deviceName} stops the script the next time it checks in.`
      : "Running. The latest output is shown below; this page updates on its own.";
  }
  return null;
}

/** The program the agent started, with its path, as the agent reported it (ADR-0064). */
function RunProgramText({ run }: { run: JobRun }) {
  const text = programText(run);
  if (!text) return <>—</>;
  const p = run.program;
  const note = programNote(p);
  return (
    <>
      <span className={p ? undefined : "text-muted"}>{text}</span>
      {note && <span className="block text-xs text-warn">{note}</span>}
      {p && <span className="block font-mono text-xs break-all text-muted">{p.path}</span>}
    </>
  );
}

export function RunDetailPage() {
  const { runId = "" } = useParams();
  const toast = useToast();
  const run = useApi<JobRun>(`/job-runs/${runId}`, undefined, { refetchInterval: (d) => (d && isOpen(d.status) ? 2_000 : false) });
  const [stopping, setStopping] = useState(false);
  const [removing, setRemoving] = useState(false);
  // A run a Hyper-V hold kept back never goes by itself: a person sends it (ADR-0099 section 14).
  const runNow = useApiMutation(() => api.post<void>(`/hyperv/held-runs/${runId}/run-now`), {
    invalidate: ["/jobs", "/job-runs"],
    onSuccess: () => toast.success("The run is sent to the computer."),
  });
  const stop = useApiMutation(() => api.post<JobRun>(`/job-runs/${runId}/cancel`), {
    invalidate: ["/jobs", "/job-runs"],
    onSuccess: (r) => {
      setStopping(false);
      toast.success(r.status === "canceled" ? "Canceled before it started." : "Stopping the script on the device.");
    },
  });
  const remove = useApiMutation(() => api.del<JobRun>(`/job-runs/${runId}/output`), {
    invalidate: ["/job-runs"],
    onSuccess: () => {
      setRemoving(false);
      toast.success("The run's output was removed.");
    },
  });

  if (run.isPending) return <Spinner />;
  if (run.isError) return <ErrorState error={run.error} onRetry={() => void run.refetch()} />;
  const r = run.data;
  const took = runElapsed(r);
  const open = isOpen(r.status);
  const waiting = waitingFor(r);
  // The server says whether this caller may remove output at the run's site.
  const removable = hasOutput(r) && Boolean(r.canRemoveOutput);
  // The run as JSON, with both streams: for a finished run whose output the caller may read and was not removed (ADR-0064).
  const downloadable = Boolean(r.canViewOutput) && !open && !r.outputRemovedAt;

  return (
    <>
      <PageHeader
        breadcrumb={
          <>
            <Link to="/jobs" className="hover:text-fg">
              Jobs
            </Link>
            <span className="mx-1.5" aria-hidden>
              /
            </span>
            <Link to={`/jobs/${r.jobId}`} className="hover:text-fg">
              {r.scriptName}
            </Link>
          </>
        }
        title={r.deviceName}
        subtitle={
          <>
            {r.scriptName}, started by {r.job?.createdBy ?? "someone"} <span title={formatDateTime(r.createdAt)}>{formatRelative(r.createdAt)}</span>
          </>
        }
        actions={
          <>
            {r.canCancel && r.held === "hyperv_confirm" && (
              <Button variant="primary" loading={runNow.isPending} onClick={() => runNow.mutate()}>
                Run now
              </Button>
            )}
            {r.canCancel && (
              <Button variant="danger-ghost" icon={<CircleStop className="size-4" aria-hidden />} onClick={() => setStopping(true)}>
                Stop run
              </Button>
            )}
          </>
        }
      />

      {waiting && (
        <Alert tone={r.held ? "warn" : "info"} className="mb-5">
          <span role="status">{waiting}</span>
        </Alert>
      )}
      {!open && r.error && (
        <Alert tone={ERROR_TONE[r.status] ?? "info"} className="mb-5">
          {r.error}
        </Alert>
      )}

      <div className="grid grid-cols-1 items-start gap-5 xl:grid-cols-3">
        <Card
          title="Output"
          className="min-w-0 xl:col-span-2"
          actions={
            (downloadable || removable) && (
              <div className="flex items-center gap-1.5">
                {downloadable && (
                  <DownloadButton path={outputDownload(r.id).path} params={{ download: "json" }} label="Download run" />
                )}
                {removable && (
                  <Button size="sm" variant="danger-ghost" icon={<Trash2 className="size-3.5" aria-hidden />} onClick={() => setRemoving(true)}>
                    Remove output
                  </Button>
                )}
              </div>
            )
          }
        >
          <RunOutput run={r} />
        </Card>
        <Card title="Details">
          <KeyValueList
            narrow
            items={[
              ["Status", <RunStatusBadge key="s" status={r.status} cancelRequested={r.cancelRequested} />],
              ["Exit code", r.exitCode === null ? "—" : <span className="font-mono text-xs tabular-nums">{r.exitCode}</span>],
              ["Program", <RunProgramText key="p" run={r} />],
              [
                "Device",
                <Link key="d" to={`/devices/${r.deviceId}`} className="text-accent hover:underline">
                  {r.deviceName}
                </Link>,
              ],
              [
                "Site",
                <Link key="si" to={`/sites/${r.siteId}`} className="text-accent hover:underline">
                  {r.organizationName} / {r.siteName}
                </Link>,
              ],
              ["Queued", formatDateTime(r.createdAt)],
              ["Delivered", r.sentAt ? `${formatDateTime(r.sentAt)}${r.deliveries > 1 ? ` (${r.deliveries} times)` : ""}` : "—"],
              ["Started", formatDateTime(r.startedAt)],
              ["Finished", formatDateTime(r.finishedAt)],
              ["Took", took === null ? "—" : formatElapsed(took)],
            ]}
          />
        </Card>
      </div>

      <ConfirmDialog
        open={stopping}
        onClose={() => setStopping(false)}
        onConfirm={() => stop.mutate()}
        title={`Stop the run on ${r.deviceName}?`}
        confirmLabel="Stop run"
        tone="danger"
        loading={stop.isPending}
        error={stop.error}
      >
        {r.status === "running"
          ? "The script is stopped on the device, within seconds when it is online. Whatever it already changed stays changed."
          : "It has not started, so it is canceled at once and never runs."}
      </ConfirmDialog>
      <ConfirmDialog
        open={removing}
        onClose={() => setRemoving(false)}
        onConfirm={() => remove.mutate()}
        title="Remove this run's output?"
        confirmLabel="Remove output"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        The output is emptied for everyone, and the audit log records that you removed it. Backups made before keep it.
      </ConfirmDialog>
    </>
  );
}
