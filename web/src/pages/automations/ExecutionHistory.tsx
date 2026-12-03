import { Link, useParams } from "react-router";
import { useApi, useList } from "../../api/hooks";
import { Badge, Card, EmptyState, ErrorState, PageHeader, Spinner, TableWrap, type Tone } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";
import { NODE_LABEL, type RunState, type StepState, type Workflow, type WorkflowRun } from "./model";

const RUN_TONE: Record<RunState, Tone> = { running: "info", waiting: "info", completed: "ok", failed: "danger" };
const STEP_TONE: Record<StepState, Tone> = { pending: "neutral", running: "info", waiting: "info", completed: "ok", failed: "danger", skipped: "neutral" };

/** How long a run took, or "running" (or "waiting" in a delay). */
export function duration(run: { startedAt: string; completedAt: string | null; state?: string }): string {
  if (!run.completedAt) return run.state === "waiting" ? "waiting" : "running";
  const ms = Date.parse(run.completedAt) - Date.parse(run.startedAt);
  if (!Number.isFinite(ms) || ms < 0) return "";
  if (ms < 1000) return "under a second";
  const s = Math.round(ms / 1000);
  return s < 60 ? `${s} s` : `${Math.floor(s / 60)} min ${s % 60} s`;
}

function triggerText(e: Record<string, unknown>): string {
  const kind = typeof e.kind === "string" ? e.kind : "event";
  if (kind === "alert") return `Alert: ${typeof e.alertName === "string" ? e.alertName : "opened"}`;
  if (kind === "schedule") return "Schedule";
  if (kind === "manual") return `Run by ${typeof e.by === "string" && e.by ? e.by : "hand"}`;
  return kind.replace("_", " ");
}

export function ExecutionHistory() {
  const { id = "" } = useParams();
  const url = useUrlState();
  const selected = url.get("execution");
  const workflow = useApi<Workflow>(`/automations/${id}`);
  const runs = useList<WorkflowRun>(`/automations/${id}/executions`, undefined, {
    refetchInterval: (data) => (data?.items.some((r) => r.state === "running") ? 3_000 : 30_000),
  });
  return (
    <>
      <PageHeader
        breadcrumb={
          <>
            <Link to="/automations" className="hover:text-fg">Automations</Link>
            {" / "}
            <Link to={`/automations/${id}`} className="hover:text-fg">{workflow.data?.name ?? "Workflow"}</Link>
          </>
        }
        title="History"
        subtitle="Every time this workflow ran, newest first, and what each step did."
      />
      {runs.isPending ? (
        <Spinner />
      ) : runs.isError ? (
        <ErrorState error={runs.error} onRetry={() => void runs.refetch()} />
      ) : runs.items.length === 0 ? (
        <EmptyState title="Nothing has run yet">When an event starts this workflow, or someone chooses Run now, it appears here.</EmptyState>
      ) : (
        <div className="grid gap-3 lg:grid-cols-[minmax(0,1fr)_minmax(0,1.2fr)]">
          <TableWrap>
            <table className="table-base">
              <thead>
                <tr>
                  <th>Started</th>
                  <th>Trigger</th>
                  <th className="hidden sm:table-cell">Took</th>
                  <th>Result</th>
                </tr>
              </thead>
              <tbody>
                {runs.items.map((r) => (
                  <tr key={r.id} className={r.id === selected ? "bg-accent-soft" : undefined}>
                    <td>
                      <button
                        type="button"
                        className="font-medium text-fg hover:text-accent"
                        title={formatDateTime(r.startedAt)}
                        aria-current={r.id === selected ? "true" : undefined}
                        onClick={() => url.set({ execution: r.id })}
                      >
                        {formatRelative(r.startedAt)}
                      </button>
                    </td>
                    <td className="max-w-48 truncate">{triggerText(r.triggerEvent)}</td>
                    <td className="hidden sm:table-cell">{duration(r)}</td>
                    <td>
                      <Badge tone={RUN_TONE[r.state]}>{r.state}</Badge>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
          {selected ? <ExecutionDetail id={selected} /> : <Card padded>Choose a run to see its steps.</Card>}
        </div>
      )}
    </>
  );
}

function ExecutionDetail({ id }: { id: string }) {
  const run = useApi<WorkflowRun>(`/automation-executions/${id}`, undefined, { refetchInterval: (d) => (d?.state === "running" ? 3_000 : false) });
  if (run.isPending) return <Spinner />;
  if (run.isError) return <ErrorState error={run.error} onRetry={() => void run.refetch()} />;
  const r = run.data;
  return (
    <Card
      title={
        <span className="flex items-center gap-2">
          Run of {formatDateTime(r.startedAt)} <Badge tone={RUN_TONE[r.state]}>{r.state}</Badge>
        </span>
      }
      padded
    >
      {r.error && <p className="mb-3 rounded-md bg-danger-soft p-2 text-sm text-danger">{r.error}</p>}
      <ol className="flex flex-col gap-2" aria-label="Steps">
        {(r.steps ?? []).map((s) => (
          <li key={s.id} className="rounded-md border border-line p-2.5">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="text-sm font-medium text-fg">
                {s.seq}. {NODE_LABEL[s.nodeType]} <span className="font-normal text-muted">{s.nodeId}</span>
              </span>
              <Badge tone={STEP_TONE[s.state]}>{s.state}</Badge>
            </div>
            {s.error && <p className="mt-1 text-sm text-danger">{s.error}</p>}
            {s.output && Object.keys(s.output).length > 0 && (
              <details className="mt-1 text-xs text-muted">
                <summary className="cursor-pointer">Result</summary>
                <pre className="mt-1 overflow-x-auto rounded bg-canvas p-2">{JSON.stringify(s.output, null, 2)}</pre>
              </details>
            )}
          </li>
        ))}
      </ol>
      <details className="mt-3 text-xs text-muted">
        <summary className="cursor-pointer">The event that started it</summary>
        <pre className="mt-1 overflow-x-auto rounded bg-canvas p-2">{JSON.stringify(r.triggerEvent, null, 2)}</pre>
      </details>
    </Card>
  );
}
