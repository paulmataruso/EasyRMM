import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Button, InlineError, Segmented, TextField } from "../../../../../components/ui";
import { CreateFolderTick, folderIsMissing } from "../../CreateFolderTick";
import { confirmText } from "../../winmod";
import type { CheckpointRef } from "../checkpoints/nodeActions";
import { FolderField } from "./FolderField";
import { NO_SHARE, ShareFields, shareReady, type Share } from "./ShareFields";
import { useTransferRun, useVmSize } from "./useTransfer";

/**
 * Export of a virtual machine, or of one of its checkpoints, to a folder on the computer (ADR-0099). The export is written in a folder of its
 * own and given its name when Hyper-V has finished, so the folder never holds half an export. A running machine keeps running. A virtual
 * machine can also go to a share on another computer of the organization (ADR-0115 section 5): that takes the machine's name typed and a
 * step-up, and the export carries a list of its files with their checksums.
 */
export function ExportDialog({ device, vm, checkpoint, onClose }: { device: Device; vm: { id: string; name: string }; checkpoint?: CheckpointRef; onClose: () => void }) {
  const toast = useToast();
  const [path, setPath] = useState("");
  const sizeMb = useVmSize(device, vm.id);
  const [where, setWhere] = useState<"folder" | "share">("folder");
  const [share, setShare] = useState<Share>(NO_SHARE);
  const [typed, setTyped] = useState("");
  const [createFolder, setCreateFolder] = useState(false);
  const onShare = where === "share";
  const local = useTransferRun(device, checkpoint ? "hyperv.checkpoint_export" : "hyperv.vm_export");
  const remote = useTransferRun(device, "hyperv.vm_export_share");
  const run = onShare ? remote : local;
  const ready = onShare ? shareReady(share) && typed.trim() === vm.name : path.trim() !== "";
  // The tick belongs to the folder that was refused: another one is asked about again.
  function otherFolder() {
    setCreateFolder(false);
    local.reset();
    remote.reset();
  }
  const what = checkpoint ? `checkpoint "${checkpoint.name}" of ${vm.name}` : vm.name;
  function start() {
    const params: Record<string, unknown> = { vmId: vm.id, vmName: vm.name, path: onShare ? share.path.trim() : path.trim(), sizeMb };
    if (checkpoint) params.checkpointId = checkpoint.id;
    if (onShare) params.shareDeviceId = share.deviceId;
    if (createFolder) params.createFolder = true;
    run.mutate(
      { params, confirm: onShare ? confirmText("hyperv.vm_export_share", vm.name) : undefined },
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
          <Button variant="primary" disabled={!ready || run.isPending} loading={run.isPending} onClick={start}>
            Export
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        {!checkpoint && (
          <Segmented
            label="Export to"
            value={where}
            onChange={(v) => {
              setWhere(v);
              otherFolder();
            }}
            options={[
              { value: "folder", label: "A folder on this computer" },
              { value: "share", label: "A share on another computer" },
            ]}
          />
        )}
        <p>
          The export is made in a folder named <span className="font-mono">{vm.name}</span> inside the folder you choose. {checkpoint ? "It holds the machine as it was at that checkpoint." : "A running machine keeps running."}
        </p>
        {onShare ? (
          <>
            <ShareFields
              device={device}
              value={share}
              onChange={(s) => {
                setShare(s);
                otherFolder();
              }}
              label="Folder on the share to export into"
            />
            <Alert tone="warn">
              The export holds the whole disks of {vm.name}, and its memory when it is running, as files on the share. Anyone who can read the share can read them.
            </Alert>
            <TextField label={`Type ${vm.name} to confirm`} aria-label="Virtual machine name" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
          </>
        ) : (
          <FolderField
            device={device}
            label="Export into this folder"
            value={path}
            onChange={(v) => {
              setPath(v);
              otherFolder();
            }}
            neededMb={sizeMb}
          />
        )}
        <Alert tone="info">The export runs on the computer and goes on if the agent restarts. Follow it in Tasks.</Alert>
        <InlineError error={run.error} />
        {(createFolder || folderIsMissing(run.error)) && <CreateFolderTick checked={createFolder} onChange={setCreateFolder} />}
      </div>
    </Dialog>
  );
}
