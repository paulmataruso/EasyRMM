import { useState } from "react";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, Field, Input, InlineError } from "../../../../../components/ui";
import { useToast } from "../../../../../components/Toast";
import { confirmText } from "../../winmod";
import { folderOf } from "../storage/disks";
import type { DiskDialogProps } from "../storage/disks";
import { FolderField } from "./FolderField";
import { useTransferRun } from "./useTransfer";

/** Moves one disk of a virtual machine to another folder of the same computer (ADR-0115 section 4). The machine can keep running. */
export function MoveDiskDialog({ device, target, onClose }: DiskDialogProps) {
  const toast = useToast();
  const [path, setPath] = useState("");
  const [typed, setTyped] = useState("");
  const run = useTransferRun(device, "hyperv.vhd_move");
  const { disk, drive } = target;
  if (!drive) return null;
  const { vm } = drive;
  const sizeMb = Math.ceil(disk.fileSizeBytes / 2 ** 20);
  const ready = path.trim() !== "" && typed.trim() === vm.name;
  function start() {
    if (!drive) return;
    run.mutate(
      {
        params: { vmId: vm.id, vmName: vm.name, controller: drive.controller, number: drive.number, location: drive.location, diskPath: disk.path, path: path.trim(), sizeMb },
        confirm: confirmText("hyperv.vhd_move", vm.name),
      },
      {
        onSuccess: () => {
          toast.success(`Moving ${disk.name}. Follow it in Tasks.`);
          onClose();
        },
      },
    );
  }
  return (
    <Dialog
      open
      onClose={onClose}
      title={`Move the disk ${disk.name}`}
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
        <p className="break-all">
          Only this disk of {vm.name} moves, from {folderOf(disk.path)} to the folder below. {vm.state === "running" ? "The machine keeps running. " : ""}It keeps using the old file until
          Hyper-V says the move is done. Move several disks one at a time.
        </p>
        <FolderField device={device} label="New folder" value={path} onChange={setPath} neededMb={sizeMb} />
        <Field label={`Type ${vm.name} to confirm`}>
          <Input aria-label="Virtual machine name" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        </Field>
        <Alert tone="info">Follow the move in Tasks. It goes on if the agent restarts.</Alert>
        <InlineError error={run.error} />
      </div>
    </Dialog>
  );
}
