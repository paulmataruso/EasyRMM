import type { Device } from "../../../../../api/types";
import { ConfirmDialog } from "../../../../../components/Dialog";
import { useHostChange } from "./useHostChange";

/**
 * Restarts the Virtual Machine Management service (ADR-0099 section 4). Tier 2: the computer's name is typed. The script refuses while
 * a Hyper-V job or an EasyRMM operation is open and on a cluster node, so the dialog only has to say what the restart does.
 */
export function RestartServiceDialog({ device, onClose }: { device: Device; onClose: () => void }) {
  const change = useHostChange(device.id, device.name);
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Restart the Hyper-V service"
      confirmLabel="Restart service"
      tone="danger"
      confirmText={device.name}
      loading={change.isPending}
      error={change.error}
      onConfirm={() => change.mutate({ action: "hyperv.service_restart" }, { onSuccess: onClose })}
    >
      <p>
        This restarts the Hyper-V Virtual Machine Management service on {device.name}. Virtual machines keep running, but you cannot manage them for a
        moment, and every job Hyper-V is running stops being tracked by it.
      </p>
      <p className="mt-2">It is refused while a Hyper-V job or an EasyRMM operation is running, so nothing is lost by it. Wait for the job to end, then try again.</p>
    </ConfirmDialog>
  );
}
