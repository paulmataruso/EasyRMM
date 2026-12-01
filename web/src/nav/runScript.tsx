import { useState } from "react";
import { Link, useNavigate } from "react-router";
import { Play } from "lucide-react";
import { api, errorMessage } from "../api/client";
import { useApiMutation, useList } from "../api/hooks";
import type { Device, Job, PatchStatus, Script } from "../api/types";
import { useAuth } from "../auth/AuthContext";
import { useToast } from "../components/Toast";
import { RunScriptDialog } from "../pages/scripts/RunScriptDialog";
import { cannotRunReason, pwshWarning, scriptCovers } from "../pages/scripts/scriptText";
import { selfPatching } from "../pages/scripts/selfPatching";
import type { RowMenuItem } from "./RowMenu";

/** How long a job waits for a device that is offline: the Run dialog's own default. */
const WAIT_HOURS = 24;

/** Whether a script is offered on a device: the device runs scripts for this person and its platform takes the shell. */
function offered(d: Device, s: Script): boolean {
  return s.canRun && scriptCovers(s, d) && cannotRunReason(d, s.shell) === null;
}

/**
 * "Run script" in a device row's menu: the person's favourite scripts that can run on the device. Choosing one runs it
 * the way the Run dialog would with nothing typed in: its own timeout, no arguments, waiting up to a day for a device
 * that is offline. Where the dialog would show the person something first (a PowerShell 7 script on a device without
 * it, a script that installs updates itself) the dialog opens for that script and device instead.
 *
 * `open` is the device whose menu is showing; the favourites load only while it is.
 */
export function useRunScript(open: Device | null) {
  const { can } = useAuth();
  const navigate = useNavigate();
  const toast = useToast();
  const canPatch = can("patch.view");
  const [asking, setAsking] = useState<{ script: Script; device: Device } | null>(null);
  const favorites = useList<Script>(open && cannotRunReason(open) === null ? "/scripts" : null, { favorite: "true" });

  const start = useApiMutation(
    async ({ script, device }: { script: Script; device: Device }) => {
      // The list carries no script text; the dialog's questions depend on it.
      const full = await api.get<Script>(`/scripts/${script.id}`);
      const reason = scriptCovers(full, device) ? cannotRunReason(device, full.shell) : "That script does not run on this device.";
      if (reason) throw new Error(reason);
      const patching = canPatch && (await api.get<PatchStatus>("/patching")).configured;
      if (pwshWarning(full, [device]) !== null || (patching && selfPatching(full.shell, full.body ?? "").length > 0)) return { ask: full };
      return { job: await api.post<Job>("/jobs", { scriptId: full.id, deviceIds: [device.id], args: [], timeoutSeconds: full.timeoutSeconds, waitHours: WAIT_HOURS }) };
    },
    {
      invalidate: ["/jobs", "/job-runs"],
      onSuccess: ({ ask, job }, { script, device }) => {
        if (ask) return setAsking({ script: ask, device });
        if (!job) return;
        const view = (
          <Link to={`/jobs/${job.id}`} className="font-medium text-accent hover:underline">
            View the job
          </Link>
        );
        toast.success(
          device.online ? (
            <>
              Started {script.name} on {device.name}. {view}
            </>
          ) : (
            <>
              {device.name} is offline. {script.name} is queued and runs when it is back online, for up to a day. {view}
            </>
          ),
        );
      },
    },
  );

  /** The submenu's entries for a device whose menu is open. */
  function entries(device: Device): RowMenuItem[] {
    const toScripts = () => navigate("/scripts");
    if (favorites.isPending) return [{ key: "loading", label: "Loading your favourites…", disabled: true }];
    if (favorites.isError) return [{ key: "failed", label: "Your favourites could not be loaded.", disabled: true }];
    if (favorites.items.length === 0) return [{ key: "none", label: "You have no favourite scripts yet. Open Scripts to star some.", onSelect: toScripts }];
    const here = favorites.items.filter((s) => offered(device, s));
    if (here.length === 0) return [{ key: "none-here", label: "None of your favourite scripts run on this device. Open Scripts.", onSelect: toScripts }];
    return here.map((script) => ({
      key: script.id,
      label: script.name,
      onSelect: () =>
        start.mutate(
          { script, device },
          { onError: (e) => toast.error(`${script.name} did not start on ${device.name}. ${errorMessage(e)}`) },
        ),
    }));
  }

  return {
    /** The menu item for a device, or null where the person may not run scripts on it. */
    item(device: Device): RowMenuItem | null {
      if (cannotRunReason(device) !== null) return null;
      return { key: "run-script", label: "Run script", icon: <Play className="size-4" aria-hidden />, submenu: open?.id === device.id ? entries(device) : [] };
    },
    dialog: (
      <RunScriptDialog
        open={asking !== null}
        onClose={() => setAsking(null)}
        script={asking?.script}
        device={asking?.device}
      />
    ),
  };
}
