import { Link } from "react-router";
import { useList } from "../api/hooks";
import type { Device, DeviceScriptRun } from "../api/types";
import { Dialog } from "../components/Dialog";
import { ErrorState, Spinner } from "../components/ui";
import { RunOutputPanel } from "../pages/scripts/DeviceScriptRuns";
import { RunStatusBadge } from "../pages/scripts/parts";
import { isOpen } from "../pages/scripts/scriptText";

/** A job just started on one device from Run script in the tree's menu. */
export interface StartedRun {
  jobId: string;
  scriptName: string;
  device: Device;
}

/**
 * The card that opens when a script is started from Run script in a device's menu: what that run prints, and nothing
 * around it. Live while the script runs, then the whole output, the way the Scripts page shows a run's output. Closing
 * the card leaves the run alone; its page has the output afterwards.
 */
export function RunOutputCard({ started, onClose }: { started: StartedRun | null; onClose: () => void }) {
  const jobId = started?.jobId;
  // The run is found among the device's own runs, which carry what the output view needs. It is looked at again
  // until it has ended.
  const runs = useList<DeviceScriptRun>(started ? `/devices/${encodeURIComponent(started.device.id)}/script-runs` : null, undefined, {
    refetchInterval: (d) => {
      const r = d?.items.find((x) => x.jobId === jobId);
      return !r || isOpen(r.status) ? 2_000 : false;
    },
  });
  const run = runs.items.find((r) => r.jobId === jobId);
  const device = started?.device;

  let body: React.ReactNode = null;
  if (device) {
    const waitingOffline = !device.online && (!run || run.status === "queued" || run.status === "sent");
    if (runs.isError && !run) {
      body = <ErrorState error={runs.error} onRetry={() => void runs.refetch()} compact />;
    } else if (waitingOffline) {
      body = (
        <p className="text-sm text-muted">
          {device.name} is offline. The script is queued and runs when the device is back online, for up to a day. Its output shows here
          then, and on the run&rsquo;s page.
        </p>
      );
    } else if (!run) {
      body = <Spinner label="Starting…" />;
    } else {
      body = <RunOutputPanel run={run} only />;
    }
  }

  return (
    <Dialog
      open={started !== null}
      onClose={onClose}
      size="lg"
      title={started ? `${started.scriptName} on ${started.device.name}` : ""}
      description={
        run ? (
          <span className="inline-flex items-center gap-2">
            <RunStatusBadge status={run.status} cancelRequested={run.cancelRequested} />
            {run.exitCode !== null && <span>Exit code {run.exitCode}</span>}
          </span>
        ) : undefined
      }
      footer={
        run ? (
          <Link to={`/jobs/${run.jobId}/runs/${run.id}`} onClick={onClose} className="text-sm text-accent hover:underline">
            Open the run&rsquo;s page
          </Link>
        ) : undefined
      }
    >
      {body}
    </Dialog>
  );
}
