import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { useToast } from "../../../../../components/Toast";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, Field, Input, InlineError, Segmented } from "../../../../../components/ui";
import { confirmText } from "../../winmod";
import type { VmRow } from "../types";
import { FolderField } from "./FolderField";
import { useTransferRun, useVmSize } from "./useTransfer";

/** Moves a virtual machine's files (configuration, disks, checkpoints) to another folder of the same computer. The machine can keep running. */
export function MoveStorageDialog({ device, vm, onClose }: { device: Device; vm: VmRow; onClose: () => void }) {
  const toast = useToast();
  const [path, setPath] = useState("");
  const [typed, setTyped] = useState("");
  const [scope, setScope] = useState<"all" | "config">("all");
  const config = scope === "config";
  const sizeMb = useVmSize(device, vm.id);
  const run = useTransferRun(device, "hyperv.vm_move_storage");
  const ready = path.trim() !== "" && typed.trim() === vm.name;
  function start() {
    run.mutate(
      { params: { vmId: vm.id, vmName: vm.name, path: path.trim(), scope, sizeMb: config ? 0 : sizeMb }, confirm: confirmText("hyperv.vm_move_storage", vm.name) },
      {
        onSuccess: () => {
          toast.success(`Moving the storage of ${vm.name}. Follow it in Tasks.`);
          onClose();
        },
      },
    );
  }
  return (
    <Dialog
      open
      onClose={onClose}
      title={`Move the storage of ${vm.name}`}
      size="md"
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" disabled={!ready || run.isPending} loading={run.isPending} onClick={start}>
            Move
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        <Segmented
          label="What to move"
          options={[
            { value: "all", label: "Everything" },
            { value: "config", label: "Configuration only" },
          ]}
          value={scope}
          onChange={setScope}
        />
        <p>
          {config ? "The configuration, the checkpoint settings, the paging file and the guest state go to the new folder, which must be new or hold no files. The disks stay where they are." : "The configuration, the disks and the checkpoint files go to the new folder, which must be new or hold no files."}{" "}
          {vm.state === "running" ? "The machine keeps running. " : ""}The machine is not changed until Hyper-V says the move is done.
        </p>
        <FolderField device={device} label="New folder" value={path} onChange={setPath} neededMb={config ? 0 : sizeMb} />
        <Field label={`Type ${vm.name} to confirm`}>
          <Input aria-label="Virtual machine name" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        </Field>
        <Alert tone="info">Follow the move in Tasks. It goes on if the agent restarts.</Alert>
        <InlineError error={run.error} />
      </div>
    </Dialog>
  );
}
