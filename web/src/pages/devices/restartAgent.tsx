import { RotateCw } from "lucide-react";
import { useState, type ReactNode } from "react";
import { api } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { Device, Job } from "../../api/types";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import type { DeviceAction } from "./DeviceActions";

// Restarting a device's EasyRMM agent from the console. The agent asks the computer's service manager to restart it a few
// seconds later, answers the job, and is back within a minute. Tier 2: the computer's name is typed. A computer whose
// agent is updating, or is too old to do it, is refused with the reason.

/** True when someone may restart this device's agent: the server decides (device.edit; Windows or Linux with an agent). */
export function canRestartAgent(d: Device): boolean {
  return d.canRestartAgent;
}

/** The dialog: what happens, the name to type, and the server's reason when it says no. */
export function RestartAgentDialog({ device: d, open, onClose }: { device: Device; open: boolean; onClose: () => void }) {
  const toast = useToast();
  const restart = useApiMutation((confirm: string) => api.post<Job>(`/devices/${d.id}/agent-restart`, { confirm }), {
    invalidate: [`/devices/${d.id}`, "/devices", "/jobs"],
    onSuccess: () => {
      toast.success(`${d.name} is restarting its agent. It reports back in a minute or two.`);
      onClose();
    },
  });
  return (
    <ConfirmDialog
      open={open}
      onClose={onClose}
      onConfirm={() => restart.mutate(d.name)}
      title={`Restart the agent on ${d.name}?`}
      confirmLabel="Restart agent"
      confirmText={d.name}
      loading={restart.isPending}
      error={restart.error}
    >
      <div className="space-y-2">
        <p>
          The EasyRMM agent on {d.name} restarts a few seconds after it gets the request, through the computer&apos;s own service manager. The computer
          and its programs are not restarted. A script that is running when the agent stops is cut short, and the computer is out of contact for a minute or
          so.
        </p>
        <p className="text-muted">The request is recorded in the audit log. It is refused while the agent is updating.</p>
      </div>
    </ConfirmDialog>
  );
}

/** The device page's Restart agent action, and the dialog it opens. */
export function useRestartAction(d: Device): { action: DeviceAction | null; dialog: ReactNode } {
  const [open, setOpen] = useState(false);
  if (!canRestartAgent(d)) return { action: null, dialog: null };
  return {
    action: { id: "restart", label: "Restart agent…", icon: <RotateCw className="size-4" aria-hidden />, onSelect: () => setOpen(true), disabledReason: d.online ? undefined : "The agent must be online." },
    dialog: <RestartAgentDialog device={d} open={open} onClose={() => setOpen(false)} />,
  };
}
