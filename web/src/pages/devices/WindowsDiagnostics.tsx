// Windows' volume scan and memory test (ADR-0065, slice 7), on a Windows computer's Hardware tab. Each is a signed job
// under disk.selftest (Site Administrator and up, at the computer's site), asks first, and is recorded. The scan is
// `chkdsk /scan`: online and read only, it repairs nothing. The memory test is Windows' own Memory Diagnostic, which runs
// before Windows starts at the next restart: EasyRMM schedules it and never restarts the computer.
import { useState } from "react";
import { Link } from "react-router";
import { api } from "../../api/client";
import { useApiMutation, useList } from "../../api/hooks";
import type { Device, Job, JobRun } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, Card, InlineError, TextField } from "../../components/ui";
import { formatRelative } from "../../lib/format";
import { isOpen } from "../scripts/scriptText";
import { RunStatusBadge } from "../scripts/parts";

type Asking = "chkdsk" | "memtest";

const DRIVE = /^[A-Za-z]:$/;

export function WindowsDiagnostics({ device, firstDrive }: { device: Pick<Device, "id" | "platform" | "organizationId" | "siteId" | "agent">; firstDrive?: string }) {
  const { can, canAt } = useAuth();
  const toast = useToast();
  const [drive, setDrive] = useState(firstDrive ?? "C:");
  const [asking, setAsking] = useState<Asking | null>(null);
  const allowed = device.platform === "windows" && device.agent !== null && canAt("disk.selftest", { organizationId: device.organizationId, siteId: device.siteId });
  const viewJobs = can("job.view");
  const runs = useList<JobRun>(allowed && viewJobs ? "/job-runs" : null, { deviceId: device.id, kind: "disk_selftest" }, {
    refetchInterval: (data) => (data?.items.some((r) => isOpen(r.status)) ? 4_000 : 60_000),
  });
  const run = useApiMutation((body: { action: string; volume?: string }) => api.post<Job>(`/devices/${device.id}/windows-diagnostics`, body), {
    invalidate: ["/jobs", "/job-runs"],
    onSuccess: (_job, body) => {
      setAsking(null);
      toast.success(
        {
          chkdsk: `Started the scan of ${body.volume}. Its output shows below when the agent reports.`,
          memtest: "The memory test is scheduled for the next restart. Restart the computer when it can be out of use for a while.",
          memtest_cancel: "The memory test is no longer scheduled.",
          memtest_result: "Reading the last memory test result. Its output shows below when the agent reports.",
        }[body.action] ?? "Asked.",
      );
    },
  });
  if (!allowed) return null;
  const letter = drive.trim().toUpperCase();
  const valid = DRIVE.test(letter);
  const mine = runs.items.filter((r) => r.scriptName.startsWith("Windows diagnostic: ")).slice(0, 4);
  return (
    <Card title="Volume scan and memory test">
      <div className="flex flex-col gap-4">
        <p className="text-xs text-muted">
          These run on this computer as signed jobs and are recorded in the audit log. Neither repairs anything.
        </p>
        <div className="flex flex-col gap-2">
          <h3 className="text-sm font-semibold">Scan a volume</h3>
          <p className="text-xs text-muted">
            Runs <code>chkdsk /scan</code>: an online, read-only scan of one drive while Windows keeps running. It can take a long time on a large
            volume, and it slows the drive meanwhile. A scan that finds a problem ends as failed: read its output.
          </p>
          <div className="flex flex-wrap items-end gap-2">
            <TextField
              label="Drive"
              value={drive}
              onChange={(e) => setDrive(e.target.value)}
              maxLength={2}
              className="w-24"
              error={drive !== "" && !valid ? "A letter and a colon, like C:" : null}
            />
            <Button size="sm" disabled={!valid} onClick={() => setAsking("chkdsk")}>
              Scan volume
            </Button>
          </div>
        </div>
        <div className="flex flex-col gap-2">
          <h3 className="text-sm font-semibold">Memory test</h3>
          <p className="text-xs text-muted">
            Windows' Memory Diagnostic runs before Windows starts, so it runs at the next restart, and the computer is out of use while it does (many
            minutes). EasyRMM only schedules it: it does not restart the computer. After Windows has started again, read the result here.
          </p>
          <div className="flex flex-wrap gap-2">
            <Button size="sm" onClick={() => setAsking("memtest")}>
              Schedule memory test
            </Button>
            <Button size="sm" variant="secondary" loading={run.isPending && run.variables?.action === "memtest_cancel"} onClick={() => run.mutate({ action: "memtest_cancel" })}>
              Cancel the scheduled test
            </Button>
            <Button size="sm" variant="secondary" loading={run.isPending && run.variables?.action === "memtest_result"} onClick={() => run.mutate({ action: "memtest_result" })}>
              Show last result
            </Button>
          </div>
        </div>
        {run.isError && !asking && <InlineError error={run.error} />}
        {mine.length > 0 && (
          <ul className="divide-y divide-line overflow-hidden rounded-lg border border-line text-sm">
            {mine.map((r) => (
              <li key={r.id} className="flex flex-wrap items-center justify-between gap-2 px-3 py-2">
                <span className="min-w-0 break-words">{r.scriptName.replace(/^Windows diagnostic: /, "")}</span>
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
      </div>
      {asking === "chkdsk" && (
        <ConfirmDialog
          open
          onClose={() => setAsking(null)}
          onConfirm={() => run.mutate({ action: "chkdsk", volume: letter })}
          title={`Scan drive ${letter}`}
          confirmLabel="Start scan"
          loading={run.isPending}
          error={run.error}
        >
          <p className="text-sm">The scan only reads. It can take a long time and slows the drive while it runs.</p>
        </ConfirmDialog>
      )}
      {asking === "memtest" && (
        <ConfirmDialog
          open
          onClose={() => setAsking(null)}
          onConfirm={() => run.mutate({ action: "memtest" })}
          title="Schedule the memory test"
          confirmLabel="Schedule memory test"
          tone="danger"
          loading={run.isPending}
          error={run.error}
        >
          <p className="text-sm">
            The next time this computer restarts, Windows runs its memory test first and the computer is out of use until it ends, which can take a long
            time. Whoever restarts it next, for any reason, starts the test. EasyRMM does not restart it now.
          </p>
        </ConfirmDialog>
      )}
    </Card>
  );
}
