// A disk's self-test (ADR-0065, slice 7), in the disk's panel: start the drive's own short or extended self-test, or read
// its self-test log. A test writes a command to the drive, so it needs disk.selftest (Site Administrator and up, at the
// computer's site), asks first, and is recorded. It never starts by itself (a schedule a person set may start one).
// On Linux the job runs smartctl; on Windows the agent sends the commands itself.
import { useId, useState } from "react";
import { Link } from "react-router";
import { api } from "../../api/client";
import { useApiMutation, useList } from "../../api/hooks";
import type { Device, Job, JobRun } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, InlineError } from "../../components/ui";
import { formatRelative } from "../../lib/format";
import { isOpen } from "../scripts/scriptText";
import { RunStatusBadge } from "../scripts/parts";

type Action = "short" | "extended" | "log";

/** What each confirmation says. The log is a read and asks nothing. */
export const SELF_TEST_WORDS: Record<Exclude<Action, "log">, { title: string; button: string; body: string }> = {
  short: {
    title: "Start a short self-test",
    button: "Start short test",
    body: "The drive runs the test by itself, in about two minutes, and stays usable.",
  },
  extended: {
    title: "Start an extended self-test",
    button: "Start extended test",
    body: "The drive reads its whole surface by itself. This can take hours, and the drive may be slower while it runs.",
  },
};

export function DiskSelfTest({
  device,
  diskKey,
  diskName,
}: {
  device: Pick<Device, "id" | "platform" | "organizationId" | "siteId" | "agent">;
  diskKey: string;
  diskName: string;
}) {
  const { can, canAt } = useAuth();
  const toast = useToast();
  const headingId = useId();
  const [asking, setAsking] = useState<Exclude<Action, "log"> | null>(null);
  const allowed = (device.platform === "linux" || device.platform === "windows") && device.agent !== null && canAt("disk.selftest", { organizationId: device.organizationId, siteId: device.siteId });
  const viewJobs = can("job.view");
  const runs = useList<JobRun>(allowed && viewJobs ? "/job-runs" : null, { deviceId: device.id, kind: "disk_selftest" }, {
    refetchInterval: (data) => (data?.items.some((r) => isOpen(r.status)) ? 4_000 : 60_000),
  });
  const start = useApiMutation((action: Action) => api.post<Job>(`/devices/${device.id}/disks/${encodeURIComponent(diskKey)}/self-test`, { action }), {
    invalidate: ["/jobs", "/job-runs"],
    onSuccess: (_job, action) => {
      setAsking(null);
      toast.success(
        action === "log"
          ? `Reading the self-test log of ${diskName}. Its output shows below when the agent reports.`
          : `Asked the drive ${diskName} to start the ${action} self-test. Read its log afterwards for the result.`,
      );
    },
  });
  if (!allowed) return null;
  const mine = runs.items.filter((r) => r.scriptName.endsWith(`: ${diskName}`)).slice(0, 4);
  return (
    <section aria-labelledby={headingId} className="flex flex-col gap-2">
      <h3 id={headingId} className="text-sm font-semibold">
        Self-test
      </h3>
      <p className="text-xs text-muted">
        The drive tests itself, in the background.{" "}
        {device.platform === "linux"
          ? "It needs smartctl (the smartmontools package) on the computer; EasyRMM never installs it."
          : "EasyRMM sends the drive's own self-test command itself; nothing is installed."}{" "}
        The result is in the drive's log: EasyRMM reads it with the next hardware reading, and a failed test makes the disk Failing. Each request is recorded
        in the audit log.
      </p>
      <div className="flex flex-wrap gap-2">
        <Button size="sm" onClick={() => setAsking("short")}>
          Short self-test
        </Button>
        <Button size="sm" onClick={() => setAsking("extended")}>
          Extended self-test
        </Button>
        <Button size="sm" variant="secondary" loading={start.isPending && start.variables === "log"} onClick={() => start.mutate("log")}>
          Show self-test log
        </Button>
      </div>
      {start.isError && !asking && <InlineError error={start.error} />}
      {mine.length > 0 && (
        <ul className="divide-y divide-line overflow-hidden rounded-lg border border-line text-sm">
          {mine.map((r) => (
            <li key={r.id} className="flex flex-wrap items-center justify-between gap-2 px-3 py-2">
              <span className="min-w-0 break-words">{r.scriptName.replace(/^Drive /, "").replace(/: .*$/, "")}</span>
              <span className="flex items-center gap-3 text-xs text-muted">
                <RunStatusBadge status={r.status} cancelRequested={r.cancelRequested} />
                <span>{formatRelative(r.createdAt)}</span>
                {viewJobs && (
                  <Link to={`/jobs/${r.jobId}/runs/${r.id}`} className="text-accent hover:underline">
                    Output
                  </Link>
                )}
              </span>
            </li>
          ))}
        </ul>
      )}
      {asking && (
        <ConfirmDialog
          open
          onClose={() => setAsking(null)}
          onConfirm={() => start.mutate(asking)}
          title={`${SELF_TEST_WORDS[asking].title} on ${diskName}`}
          confirmLabel={SELF_TEST_WORDS[asking].button}
          loading={start.isPending}
          error={start.error}
        >
          <p className="text-sm">{SELF_TEST_WORDS[asking].body}</p>
          <p className="mt-2 text-sm text-muted">
            The result is in the drive's self-test log. EasyRMM reads it with the next hardware reading; choose Show self-test log to see it at once.
          </p>
        </ConfirmDialog>
      )}
    </section>
  );
}
