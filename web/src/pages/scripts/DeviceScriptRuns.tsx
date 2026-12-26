import { useState } from "react";
import { Link } from "react-router";
import { ChevronDown, ChevronRight, ScrollText } from "lucide-react";
import { auditedRead, useApi, useList } from "../../api/hooks";
import type { DeviceScriptRun, JobRunOutput } from "../../api/types";
import { Button, EmptyState, ErrorState, Spinner, TableWrap } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { LiveOutput } from "../jobs/RunDetailPage";
import { OutputView, RunStatusBadge } from "./parts";
import { formatBytes, formatElapsed, isOpen, runElapsed } from "./scriptText";

/**
 * The script runs on one device, newest first, with what each printed (ADR-0064, "Full output"). A run's output is
 * read when its row is opened, never with the list.
 */
export function DeviceScriptRuns({ deviceId, startedJobId }: { deviceId: string; startedJobId?: string }) {
  // Cursors of the pages shown: each page loads itself, and the last offers the next.
  const [cursors, setCursors] = useState<string[]>([""]);
  // Undefined until a row is chosen: the run just started from this page shows its output by itself.
  const [open, setOpen] = useState<string | null | undefined>(undefined);
  return (
    <section aria-labelledby="device-runs-title" className="mt-8">
      <h2 id="device-runs-title" className="text-base font-semibold">
        Runs on this device
      </h2>
      <p className="mb-3 text-sm text-muted">Newest first. Open a run to see everything it printed.</p>
      <TableWrap>
        <table className="table-base">
          <thead>
            <tr>
              <th>Script</th>
              <th className="hidden sm:table-cell">Started by</th>
              <th>When</th>
              <th>Status</th>
              <th className="hidden md:table-cell">Exit code</th>
              <th className="hidden md:table-cell">Took</th>
              <th className="hidden lg:table-cell">Output</th>
            </tr>
          </thead>
          <RunPages
            key={deviceId}
            deviceId={deviceId}
            cursors={cursors}
            open={open}
            startedJobId={startedJobId}
            onToggle={(id, shown) => setOpen(shown ? null : id)}
            onMore={(next) => setCursors((c) => [...c, next])}
          />
        </table>
      </TableWrap>
    </section>
  );
}

function RunPages({
  deviceId,
  cursors,
  open,
  startedJobId,
  onToggle,
  onMore,
}: {
  deviceId: string;
  cursors: string[];
  open: string | null | undefined;
  startedJobId?: string;
  onToggle: (id: string, shown: boolean) => void;
  onMore: (next: string) => void;
}) {
  return (
    <>
      {cursors.map((cursor, i) => (
        <RunPage key={cursor} deviceId={deviceId} cursor={cursor} first={i === 0} last={i === cursors.length - 1} open={open} startedJobId={startedJobId} onToggle={onToggle} onMore={onMore} />
      ))}
    </>
  );
}

function RunPage({
  deviceId,
  cursor,
  first,
  last,
  open,
  startedJobId,
  onToggle,
  onMore,
}: {
  deviceId: string;
  cursor: string;
  first: boolean;
  last: boolean;
  open: string | null | undefined;
  startedJobId?: string;
  onToggle: (id: string, shown: boolean) => void;
  onMore: (next: string) => void;
}) {
  const runs = useList<DeviceScriptRun>(`/devices/${encodeURIComponent(deviceId)}/script-runs`, { cursor: cursor || undefined }, {
    // A run still going changes: look again until nothing on the page is open.
    refetchInterval: (d) => (d?.items.some((r) => isOpen(r.status)) ? 5_000 : false),
  });
  const message = (node: React.ReactNode) => (
    <tbody>
      <tr>
        <td colSpan={7}>{node}</td>
      </tr>
    </tbody>
  );
  if (runs.isPending) return message(<Spinner label="Loading runs…" />);
  if (runs.isError) return message(<ErrorState error={runs.error} onRetry={() => void runs.refetch()} compact />);
  if (first && runs.items.length === 0) {
    return message(
      <EmptyState title="No script has run on this device" icon={<ScrollText className="size-8" aria-hidden />} compact>
        Run a script on it from the list above, and its output shows here.
      </EmptyState>,
    );
  }
  return (
    <tbody>
      {runs.items.map((r) => {
        const expanded = open === undefined ? r.jobId === startedJobId : open === r.id;
        return <RunRow key={r.id} run={r} expanded={expanded} onToggle={() => onToggle(r.id, expanded)} />;
      })}
      {last && runs.next && (
        <tr>
          <td colSpan={7} className="text-center">
            <Button size="sm" onClick={() => onMore(runs.next!)}>
              Show older runs
            </Button>
          </td>
        </tr>
      )}
    </tbody>
  );
}

function RunRow({ run: r, expanded, onToggle }: { run: DeviceScriptRun; expanded: boolean; onToggle: () => void }) {
  const took = runElapsed(r);
  const size = r.canViewOutput ? (r.outputRemovedAt ? "Removed" : formatBytes((r.stdoutBytes ?? 0) + (r.stderrBytes ?? 0))) : "Hidden";
  return (
    <>
      <tr>
        <td>
          <button
            type="button"
            className="inline-flex items-center gap-1 rounded-sm text-left font-medium hover:text-accent"
            aria-expanded={expanded}
            aria-label={`${expanded ? "Hide" : "Show"} the output of ${r.scriptName} from ${formatDateTime(r.createdAt)}`}
            onClick={onToggle}
          >
            {expanded ? <ChevronDown className="size-4 shrink-0" aria-hidden /> : <ChevronRight className="size-4 shrink-0" aria-hidden />}
            {r.scriptName}
          </button>
        </td>
        <td className="hidden sm:table-cell">{r.startedBy}</td>
        <td className="whitespace-nowrap" title={formatDateTime(r.createdAt)}>
          {formatRelative(r.createdAt)}
        </td>
        <td>
          <RunStatusBadge status={r.status} cancelRequested={r.cancelRequested} />
        </td>
        <td className="hidden whitespace-nowrap md:table-cell">{r.exitCode ?? "—"}</td>
        <td className="hidden whitespace-nowrap md:table-cell">{took === null ? "—" : formatElapsed(took)}</td>
        <td className="hidden whitespace-nowrap text-muted lg:table-cell">{size}</td>
      </tr>
      {expanded && (
        <tr>
          <td colSpan={7} className="bg-raised/40">
            <RunOutputPanel run={r} />
          </td>
        </tr>
      )}
    </>
  );
}

/**
 * What one run printed: live while it runs, then the whole of it, loaded when this opens. `only` shows the output and
 * nothing around it, for the card that opens after Run script in the tree's menu: no link to the run's page (the card
 * has its own), no note about the audit log, and standard error only when the script wrote to it.
 */
export function RunOutputPanel({ run: r, only = false }: { run: DeviceScriptRun; only?: boolean }) {
  const finished = !isOpen(r.status);
  const hasOutput = (r.stdoutBytes ?? 0) + (r.stderrBytes ?? 0) > 0;
  const readable = finished && r.canViewOutput === true && !r.outputRemovedAt && hasOutput;
  const output = useApi<JobRunOutput>(readable ? `/job-runs/${r.id}/output` : null, undefined, auditedRead(["job-output", r.id]));
  const note = (text: string) => <p className="py-1 text-sm text-muted">{text}</p>;
  const link = (
    <Link to={`/jobs/${r.jobId}/runs/${r.id}`} className="text-sm text-accent hover:underline">
      Open the run&rsquo;s page
    </Link>
  );

  let body: React.ReactNode;
  if (!r.canViewOutput) {
    body = note("Hidden: you need permission to see job output at this site (job.view_sensitive).");
  } else if (!finished) {
    body = r.status === "running" ? <LiveOutput runId={r.id} /> : note("The script has not started yet. Its output shows here once it does.");
  } else if (r.outputRemovedAt) {
    body = note(`The output was removed ${formatRelative(r.outputRemovedAt)}, by retention or by someone who could read it.`);
  } else if (!hasOutput) {
    body = note("The script printed nothing to standard output or standard error.");
  } else if (output.isPending) {
    body = <Spinner label="Loading output…" />;
  } else if (output.isError) {
    body = <ErrorState error={output.error} onRetry={() => void output.refetch()} compact />;
  } else {
    const download = (what: "stdout" | "stderr") => ({ path: `/job-runs/${encodeURIComponent(r.id)}/output`, params: { download: what } });
    body = (
      <div className="flex flex-col gap-4">
        <OutputView title="Standard output" text={output.data.stdout} truncated={output.data.stdoutTruncated} emptyLabel="Nothing was written to standard output." download={download("stdout")} />
        {(!only || output.data.stderr !== "") && (
          <OutputView title="Standard error" text={output.data.stderr} truncated={output.data.stderrTruncated} emptyLabel="Nothing was written to standard error." download={download("stderr")} />
        )}
        {!only && <p className="text-xs text-muted">Opening or downloading a run&rsquo;s output is recorded in the audit log, each time.</p>}
      </div>
    );
  }
  return (
    <div className="flex flex-col gap-3 py-2">
      {r.error && <p className="text-sm text-danger">{r.error}</p>}
      {body}
      {!only && link}
    </div>
  );
}
