import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Button, InlineError } from "../../../../../components/ui";
import type { CheckpointRef } from "../checkpoints/nodeActions";
import { FolderField } from "./FolderField";
import { useTransferRun, useVmSize } from "./useTransfer";

/**
 * Export of a virtual machine, or of one of its checkpoints, to a folder on the computer (ADR-0099). The export is written in a folder of its
 * own and given its name when Hyper-V has finished, so the folder never holds half an export. A running machine keeps running.
 */
export function ExportDialog({ device, vm, checkpoint, onClose }: { device: Device; vm: { id: string; name: string }; checkpoint?: CheckpointRef; onClose: () => void }) {
  const toast = useToast();
  const [path, setPath] = useState("");
  const sizeMb = useVmSize(device, vm.id);
  const run = useTransferRun(device, checkpoint ? "hyperv.checkpoint_export" : "hyperv.vm_export");
  const what = checkpoint ? `checkpoint "${checkpoint.name}" of ${vm.name}` : vm.name;
  function start() {
    const params: Record<string, unknown> = { vmId: vm.id, vmName: vm.name, path: path.trim(), sizeMb };
    if (checkpoint) params.checkpointId = checkpoint.id;
    run.mutate(
      { params },
      {
        onSuccess: () => {
          toast.success(`Exporting ${what}. Follow it in Tasks.`);
          onClose();
        },
      },
    );
  }
  return (
    <Dialog
      open
      onClose={onClose}
      title={`Export ${what}`}
      size="md"
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" disabled={path.trim() === "" || run.isPending} loading={run.isPending} onClick={start}>
            Export
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        <p>
          The export is made in a folder named <span className="font-mono">{vm.name}</span> inside the folder you choose. {checkpoint ? "It holds the machine as it was at that checkpoint." : "A running machine keeps running."}
        </p>
        <FolderField device={device} label="Export into this folder" value={path} onChange={setPath} neededMb={sizeMb} />
        <Alert tone="info">The export runs on the computer and goes on if the agent restarts. Follow it in Tasks.</Alert>
        <InlineError error={run.error} />
      </div>
    </Dialog>
  );
}
