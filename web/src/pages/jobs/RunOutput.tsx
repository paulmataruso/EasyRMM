import { useEffect, useRef } from "react";
import { auditedRead, useApi } from "../../api/hooks";
import type { JobRun, JobRunLiveOutput, JobRunOutput } from "../../api/types";
import { ErrorState, Spinner } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { OutputView } from "../scripts/parts";
import { isOpen } from "../scripts/scriptText";

/** Whether a finished run has output the caller may read: then it is asked for, once. */
export function hasOutput(r: JobRun): boolean {
  return Boolean(r.canViewOutput && !isOpen(r.status) && !r.outputRemovedAt && (r.stdoutBytes ?? 0) + (r.stderrBytes ?? 0) > 0);
}

/**
 * The output of a run known only by its id, as a job's list of runs is: the run is read first, for what the caller may
 * see of it, and followed until it ends.
 */
export function RunOutputById({ runId }: { runId: string }) {
  const run = useApi<JobRun>(`/job-runs/${runId}`, undefined, { refetchInterval: (d) => (d && isOpen(d.status) ? 2_000 : false) });
  if (run.isPending) return <Spinner label="Loading output…" />;
  if (run.isError) return <ErrorState error={run.error} onRetry={() => void run.refetch()} />;
  return <RunOutput run={run.data} />;
}

/** The last of a running script's output (ADR-0064), polled every 2 seconds and kept scrolled to the bottom. */
export function LiveOutput({ runId }: { runId: string }) {
  const live = useApi<JobRunLiveOutput>(`/job-runs/${runId}/live-output`, undefined, {
    refetchInterval: (d) => (d && !d.running ? false : 2_000),
  });
  const box = useRef<HTMLPreElement>(null);
  const tail = live.data?.tail ?? "";
  useEffect(() => {
    const el = box.current;
    if (el) el.scrollTop = el.scrollHeight;
  }, [tail]);
  if (live.isError) return <ErrorState error={live.error} onRetry={() => void live.refetch()} />;
  if (live.isPending) return <Spinner label="Loading output…" />;
  return (
    <>
      <pre
        ref={box}
        aria-live="off"
        className="max-h-[32rem] min-h-24 overflow-auto rounded-md border border-line bg-raised px-3 py-2.5 font-mono text-xs leading-relaxed break-all whitespace-pre-wrap text-fg"
      >
        {tail || "Nothing written yet. The device sends what the script prints every 2 seconds."}
      </pre>
      {live.data.position > tail.length && (
        <p className="mt-2 text-xs text-muted">Showing the last part of the output. The whole of it is kept when the script ends.</p>
      )}
    </>
  );
}

/** A run's output as its page shows it: live, hidden, removed, empty, or what the run printed. */
export function RunOutput({ run: r }: { run: JobRun }) {
  // Each read of the output is audited, so it is asked for once, apart from the run (ADR-0063). Once the run says
  // the output was removed, the query is left and dropped.
  const output = useApi<JobRunOutput>(hasOutput(r) ? `/job-runs/${r.id}/output` : null, undefined, auditedRead(["job-output", r.id]));
  const open = isOpen(r.status);
  if (open && r.status === "running" && r.canViewOutput) return <LiveOutput runId={r.id} />;
  if (open) return <p className="text-sm text-muted">The device sends the script&rsquo;s output when it ends.</p>;
  if (!r.canViewOutput) {
    return (
      <p className="text-sm text-muted">
        Hidden: needs permission to see job output (<code className="font-mono text-xs">job.view_sensitive</code>).
      </p>
    );
  }
  if (r.outputRemovedAt) {
    return (
      <p className="text-sm text-muted">
        The output was removed <span title={formatDateTime(r.outputRemovedAt)}>{formatRelative(r.outputRemovedAt)}</span>, by retention or by someone who
        could read it.
      </p>
    );
  }
  if (!hasOutput(r)) {
    return (
      <div className="flex flex-col gap-4">
        <OutputView title="Standard output" text="" truncated={false} emptyLabel="Nothing was written to standard output." />
        <OutputView title="Standard error" text="" truncated={false} emptyLabel="Nothing was written to standard error." />
      </div>
    );
  }
  if (output.isPending) return <Spinner label="Loading output…" />;
  if (output.isError) return <ErrorState error={output.error} onRetry={() => void output.refetch()} />;
  const o = output.data;
  return (
    <div className="flex flex-col gap-4">
      <OutputView
        title="Standard output"
        text={o.stdout}
        truncated={o.stdoutTruncated}
        emptyLabel="Nothing was written to standard output."
        download={outputDownload(r.id, "stdout")}
      />
      <OutputView
        title="Standard error"
        text={o.stderr}
        truncated={o.stderrTruncated}
        emptyLabel="Nothing was written to standard error."
        download={outputDownload(r.id, "stderr")}
      />
      <p className="text-xs text-muted">Opening or downloading a run&rsquo;s output is recorded in the audit log, each time.</p>
    </div>
  );
}

/** Where the server sends a run's stream, or the run as JSON, as a file (ADR-0064). */
export function outputDownload(runId: string, what: "stdout" | "stderr" = "stdout"): { path: string; params: Record<string, string> } {
  return { path: `/job-runs/${encodeURIComponent(runId)}/output`, params: { download: what } };
}
