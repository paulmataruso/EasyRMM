import { useQuery, useQueryClient } from "@tanstack/react-query";
import { Link } from "react-router";
import type { ReactNode } from "react";
import type { Device } from "../../../../../api/types";
import { Badge, EmptyState, InlineError, TableWrap, type Tone } from "../../../../../components/ui";
import { useToast } from "../../../../../components/Toast";
import { formatRelative } from "../../../../../lib/format";
import { SkeletonTable } from "../../skeletons";
import { KEEP_FRESH_MS, readModule, type WinmodOutcome } from "../../winmod";
import { refusalText } from "../refusals";
import type { HvJob } from "../types";
import { enumText } from "../core/vmText";

/** How often Tasks reads again while one of its tasks runs (ADR-0099 section 3). */
export const TASKS_POLL_MS = 5_000;

const RUNNING = new Set(["new", "starting", "running", "suspended", "shutting_down"]);

const TONE: Record<string, Tone> = { completed: "ok", running: "info", starting: "info", new: "info", exception: "danger", killed: "danger", terminated: "warn" };

/** The tasks VMMS runs on the host: export, import, disk work, checkpoints. They go on if the agent restarts or updates. */
export function Tasks({ device }: { device: Device }) {
  const client = useQueryClient();
  const key = ["winmod", device.id, "hyperv.tasks", {}];
  const read = useQuery<WinmodOutcome<{ items: HvJob[] }>>({
    queryKey: key,
    queryFn: ({ signal }) => readModule<{ items: HvJob[] }>(device.id, "hyperv.tasks", {}, { signal, onStored: (o) => client.setQueryData(key, o) }),
    staleTime: 2_000,
    refetchInterval: (q) => (q.state.data?.data?.items.some((j) => RUNNING.has(j.state)) ? TASKS_POLL_MS : KEEP_FRESH_MS),
    refetchOnWindowFocus: true,
    retry: false,
  });
  const failure = read.data?.failure ?? null;
  if (failure) return <InlineError error={new Error(refusalText(failure))} />;
  if (!read.data?.data) return read.error ? <InlineError error={read.error} /> : <SkeletonTable title="Tasks" columns={5} rows={3} />;
  const jobs = read.data.data.items;
  if (jobs.length === 0) {
    return (
      <TableWrap>
        <EmptyState title="No tasks">Exports, imports, disk work and checkpoints started on this host show here while they run and for an hour after.</EmptyState>
      </TableWrap>
    );
  }
  return (
    <TableWrap>
      <table className="table-base">
        <thead>
          <tr>
            <th scope="col">Task</th>
            <th scope="col" className="hidden sm:table-cell">Virtual machine</th>
            <th scope="col">State</th>
            <th scope="col" className="hidden md:table-cell">Progress</th>
            <th scope="col" className="hidden md:table-cell">Started</th>
          </tr>
        </thead>
        <tbody>
          {jobs.map((j) => (
            <tr key={j.id}>
              <td>
                {j.type || "Hyper-V task"}
                {j.state === "exception" && (j.message || j.errorCode !== 0) && <div className="text-xs text-danger">{j.message || `Error ${j.errorCode}`}</div>}
              </td>
              <td className="hidden sm:table-cell">{j.vmName || "—"}</td>
              <td><Badge tone={TONE[j.state] ?? "neutral"}>{enumText(j.state)}</Badge></td>
              <td className="hidden md:table-cell tabular-nums">{RUNNING.has(j.state) ? `${j.percent}%` : j.state === "completed" ? "100%" : "—"}</td>
              <td className="hidden md:table-cell">{j.started ? formatRelative(j.started) : "—"}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </TableWrap>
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
