import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useRef, useState, type ReactNode } from "react";
import { Link } from "react-router";
import { MoreHorizontal } from "lucide-react";
import { useApi, useList } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Badge, EmptyState, IconButton, InlineError, TableWrap, type Tone } from "../../../../../components/ui";
import { useToast } from "../../../../../components/Toast";
import { formatRelative } from "../../../../../lib/format";
import { RowMenu } from "../../../../../nav/RowMenu";
import { SessionsSection, useSessions } from "../access/SessionsList";
import { SkeletonTable } from "../../skeletons";
import { KEEP_FRESH_MS, readModule, type WinmodOutcome } from "../../winmod";
import { refusalText } from "../refusals";
import type { HvJob } from "../types";
import { enumText } from "../core/vmText";
import { OperationDialog, opsPath } from "./OperationDialogs";
import { OP_STATE_TEXT, OP_STATE_TONE, opActions, stateSentence, stepText, subjectOf, type HvOperation, type OpAction } from "./operations";
import { pairLabel, pairOf } from "../migrate/move";

/** How often Tasks reads again while one of its tasks runs (ADR-0099 section 3). */
export const TASKS_POLL_MS = 5_000;

const RUNNING = new Set(["new", "starting", "running", "suspended", "shutting_down"]);

const TONE: Record<string, Tone> = { completed: "ok", running: "info", starting: "info", new: "info", exception: "danger", killed: "danger", terminated: "warn" };

/**
 * The host's tasks in two groups (ADR-0099 sections 3 and 14). Operations are what EasyRMM started: one row per record,
 * open ones first, with where they safely stand and what a person may do (Cancel, Resume, Roll back, Close, Leftovers). Other
 * Hyper-V jobs are the VMMS tasks no record names. All of them go on if the agent restarts or updates.
 */
export function Tasks({ device }: { device: Device }) {
  const client = useQueryClient();
  const { can } = useAuth();
  const key = ["winmod", device.id, "hyperv.tasks", {}];
  const read = useQuery<WinmodOutcome<{ items: HvJob[] }>>({
    queryKey: key,
    queryFn: ({ signal }) => readModule<{ items: HvJob[] }>(device.id, "hyperv.tasks", {}, { signal, onStored: (o) => client.setQueryData(key, o) }),
    staleTime: 2_000,
    refetchInterval: (q) => (q.state.data?.data?.items.some((j) => RUNNING.has(j.state)) ? TASKS_POLL_MS : KEEP_FRESH_MS),
    refetchOnWindowFocus: true,
    retry: false,
  });
  const ops = useApi<{ items: HvOperation[] }>(opsPath(device.id), undefined, {
    refetchInterval: (d) => (d?.items.some((o) => o.open) ? TASKS_POLL_MS : KEEP_FRESH_MS),
  });
  // The consoles and remote desktop sessions open through this host (ADR-0104).
  const sessions = useSessions(device);
  const sessionRows = sessions.data?.items ?? [];
  // A move's two halves name each other's host (ADR-0115 section 10: "Paired with HV2: receive web-01"): the organization's computers give the name.
  const paired = (ops.data?.items ?? []).some((o) => pairOf(o).role);
  const computers = useList<Device>("/devices", { organizationId: device.organizationId, limit: 200 }, { enabled: paired });
  const nameOf = (id: string | undefined) => (id === device.id ? device.name : computers.items.find((d) => d.id === id)?.name);
  // A job's percentage can drop between two reads (a save was seen at 20, 76 and 40); a bar must not go back, so each job shows the
  // highest value seen while it runs. An ended job is forgotten.
  const seen = useRef(new Map<string, number>());
  const [menu, setMenu] = useState<{ op: HvOperation; anchor: HTMLElement } | null>(null);
  const [active, setActive] = useState<{ op: HvOperation; which: OpAction["key"] } | null>(null);
  const failure = read.data?.failure ?? null;
  const offline = read.data?.offline === true;
  if (failure) return <InlineError error={new Error(refusalText(failure))} />;
  if (!read.data?.data && !ops.data) return read.error ? <InlineError error={read.error} /> : <SkeletonTable title="Tasks" columns={5} rows={3} />;
  const records = ops.data?.items ?? [];
  const named = new Set(records.flatMap((o) => o.winmodJobIds));
  const jobs = (read.data?.data?.items ?? []).filter((j) => !named.has(j.id));
  if (records.length === 0 && jobs.length === 0 && sessionRows.length === 0) {
    return (
      <TableWrap>
        <EmptyState title="No tasks">Exports, imports, disk work and checkpoints started on this host show here while they run and for an hour after.</EmptyState>
      </TableWrap>
    );
  }
  const items = (op: HvOperation) =>
    opActions(op, can).map((a) => ({
      key: a.key,
      label: a.label,
      tone: a.tone,
      onSelect: () => setActive({ op, which: a.key }),
    }));
  return (
    <div className="flex flex-col gap-4">
      {sessions.error && <InlineError error={sessions.error} />}
      {sessionRows.length > 0 && <SessionsSection device={device} sessions={sessionRows} />}
      {records.length > 0 && (
        <Group title="Operations" note="What EasyRMM started on this host. It is kept until it ends, and the host keeps its own record, so a restart of the agent, the server or the host does not lose it.">
          {records.map((op) => (
            <OperationRow key={op.id} op={op} pair={pairLabel(op, nameOf(op.deviceId === device.id ? op.peerDeviceIds[0] : op.deviceId))} onMenu={(anchor) => setMenu({ op, anchor })} />
          ))}
        </Group>
      )}
      {jobs.length > 0 && (
        <Group title="Other Hyper-V jobs" note="Tasks Hyper-V is running that EasyRMM did not start, or that no longer belong to an operation.">
          {jobs.map((j) => (
            <JobRow key={j.id} j={j} percent={monotonic(seen.current, j)} />
          ))}
        </Group>
      )}
      {menu && <RowMenu anchor={menu.anchor} label={subjectOf(menu.op)} items={items(menu.op)} onClose={() => setMenu(null)} />}
      {active && <OperationDialog device={device} op={active.op} which={active.which} offline={offline} onClose={() => setActive(null)} />}
    </div>
  );
}

function Group({ title, note, children }: { title: string; note: string; children: ReactNode }) {
  return (
    <section>
      <h3 className="mb-1 text-sm font-semibold">{title}</h3>
      <p className="mb-2 text-xs text-muted">{note}</p>
      <TableWrap>
        <table className="table-base">
          <thead>
            <tr>
              <th scope="col">Task</th>
              <th scope="col" className="hidden sm:table-cell">Virtual machine</th>
              <th scope="col">State</th>
              <th scope="col" className="hidden md:table-cell">Progress</th>
              <th scope="col" className="hidden md:table-cell">Started</th>
              <th scope="col"><span className="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>{children}</tbody>
        </table>
      </TableWrap>
    </section>
  );
}

function OperationRow({ op, pair, onMenu }: { op: HvOperation; pair: string | null; onMenu: (anchor: HTMLElement) => void }) {
  const sentence = stateSentence(op);
  const steps = (op.steps ?? []).filter((s) => s.state !== "pending" && s.state !== "skipped");
  return (
    <tr
      onContextMenu={(e) => {
        e.preventDefault();
        onMenu(e.currentTarget);
      }}
    >
      <td>
        <div className="font-medium">{op.action.replace(/^hyperv\./, "").replace(/_/g, " ")}</div>
        <div className="text-xs font-normal text-muted">
          {op.createdByLabel ? `Started by ${op.createdByLabel}` : "Started by EasyRMM"}
          {op.adopted ? ", found on the host" : ""}
        </div>
        {pair && <div className="mt-1 text-xs font-medium">{pair}</div>}
        {sentence && <div className="mt-1 max-w-prose text-xs text-muted">{sentence}</div>}
        {op.open && steps.length > 0 && (
          <ul className="mt-1 text-xs text-muted">
            {steps.map((s) => (
              <li key={s.index}>{stepText(s)}</li>
            ))}
          </ul>
        )}
        {op.hold && op.open && <div className="mt-1 text-xs text-warn">Restarts and shutdowns of this host wait until it ends.</div>}
      </td>
      <td className="hidden sm:table-cell">{op.vmName || "—"}</td>
      <td><Badge tone={OP_STATE_TONE[op.state] ?? "neutral"}>{OP_STATE_TEXT[op.state] ?? op.state}</Badge></td>
      <td className="hidden md:table-cell tabular-nums">{op.open ? `${op.percent}%` : op.state === "succeeded" ? "100%" : "—"}</td>
      <td className="hidden md:table-cell">{formatRelative(op.createdAt)}</td>
      <td className="text-right">
        <IconButton label={`Actions for ${subjectOf(op)}`} onClick={(e) => onMenu(e.currentTarget)}>
          <MoreHorizontal className="size-4" aria-hidden />
        </IconButton>
      </td>
    </tr>
  );
}

/** The percentage to show for a job: never lower than one already shown for it while it runs. */
export function monotonic(seen: Map<string, number>, j: Pick<HvJob, "id" | "state" | "percent">): number {
  if (!RUNNING.has(j.state)) {
    seen.delete(j.id);
    return j.percent;
  }
  const shown = Math.max(seen.get(j.id) ?? 0, j.percent);
  seen.set(j.id, shown);
  return shown;
}

function JobRow({ j, percent }: { j: HvJob; percent: number }) {
  return (
    <tr>
      <td>
        {j.type || "Hyper-V task"}
        {j.state === "exception" && (j.message || j.errorCode !== 0) && <div className="text-xs text-danger">{j.message || `Error ${j.errorCode}`}</div>}
      </td>
      <td className="hidden sm:table-cell">{j.vmName || "—"}</td>
      <td><Badge tone={TONE[j.state] ?? "neutral"}>{enumText(j.state)}</Badge></td>
      <td className="hidden md:table-cell tabular-nums">{RUNNING.has(j.state) ? `${percent}%` : j.state === "completed" ? "100%" : "—"}</td>
      <td className="hidden md:table-cell">{j.started ? formatRelative(j.started) : "—"}</td>
      <td />
    </tr>
  );
}

/** Tells the person that an operation was handed to Hyper-V and where to follow it. */
export function useTaskToast(): (what: ReactNode) => void {
  const toast = useToast();
  return (what) =>
    toast.info(
      <>
        {what} Hyper-V is working on it.{" "}
        <Link to={{ search: "?tab=hyperv&section=tasks" }} className="underline">
          Follow it in Tasks
        </Link>
        .
      </>,
    );
}
