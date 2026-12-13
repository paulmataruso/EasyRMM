import { useEffect, useRef, useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { CheckCircle2, CircleAlert, Loader2 } from "lucide-react";
import { ConfirmDialog, Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Button, TextField } from "../../../../../components/ui";
import type { Device } from "../../../../../api/types";
import { confirmText, runWinmod, useWinmodRead } from "../../winmod";
import { refusalText } from "../refusals";
import type { VmDetail, VmRow } from "../types";
import type { CheckpointList } from "./tree";
import { checkpointTypeText, defaultCheckpointName, RECOVERY_WARNING } from "./text";

/** What an operation-starting action answers (contract section 7.1). */
export interface Started {
  opId: string;
  state: string;
  alreadyStarted: boolean;
  lowSpace?: boolean;
}

/** What the checkpoint changes make stale. The list is read again a few times soon after a start: Hyper-V finishes the job on its own. */
function refreshSoon(client: ReturnType<typeof useQueryClient>, deviceId: string) {
  const drop = () =>
    client.invalidateQueries({
      queryKey: ["winmod", deviceId],
      predicate: (q) => ["hyperv.checkpoint_list", "hyperv.vm_get", "hyperv.vm_list"].includes(String(q.queryKey[2])),
    });
  void drop();
  for (const ms of [4000, 10000, 25000]) setTimeout(() => void drop(), ms);
}

/** Runs one checkpoint action; a refusal comes back as the plain sentence of the refusal table. */
export function useCheckpointRun(device: Device) {
  const client = useQueryClient();
  return useMutation<unknown, Error, { action: string; params: Record<string, unknown>; confirm?: string }>({
    mutationFn: async ({ action, params, confirm }) => {
      const out = await runWinmod<unknown>(device.id, action, params, confirm);
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onSettled: () => refreshSoon(client, device.id),
  });
}

/** A new operation ID: one per dialog, and a new one after a refusal (the same ID never starts the work twice). */
const newOpId = () => crypto.randomUUID();

const STARTED_TEXT = "Hyper-V is working on it. Follow it in Tasks.";

/**
 * Create checkpoint: tier 1, no question. It runs when the dialog opens with the default name, and says what kind of checkpoint it makes.
 */
export function CreateCheckpointDialog({ device, vm, onClose }: { device: Device; vm: VmRow; vms?: VmRow[]; onClose: () => void }) {
  const run = useCheckpointRun(device);
  const list = useWinmodRead<CheckpointList>(device.id, "hyperv.checkpoint_list", { vmId: vm.id });
  const [state, setState] = useState<"running" | "ok" | "failed">("running");
  const [text, setText] = useState("");
  const [low, setLow] = useState(false);
  const started = useRef(false);
  const mutate = run.mutateAsync;
  useEffect(() => {
    if (started.current) return;
    started.current = true;
    void (async () => {
      try {
        const out = (await mutate({ action: "hyperv.checkpoint_create", params: { vmId: vm.id, vmName: vm.name, name: defaultCheckpointName(), opId: newOpId() } })) as Started;
        setLow(out.lowSpace === true);
        setText(out.alreadyStarted ? "This was already started." : STARTED_TEXT);
        setState("ok");
      } catch (e) {
        setText(e instanceof Error ? e.message : "The action failed.");
        setState("failed");
      }
    })();
    // The request is made once, when the dialog opens.
  }, []);
  const type = list.data?.data?.checkpointType;
  return (
    <Dialog open onClose={onClose} title={`Create a checkpoint of ${vm.name}`} size="sm" footer={<Button variant="primary" onClick={onClose}>Close</Button>}>
      <div className="flex flex-col gap-3 text-sm" aria-live="polite">
        <div className="flex items-start gap-2">
          {state === "ok" ? <CheckCircle2 className="mt-0.5 size-4 shrink-0 text-ok" aria-hidden /> : state === "failed" ? <CircleAlert className="mt-0.5 size-4 shrink-0 text-danger" aria-hidden /> : <Loader2 className="mt-0.5 size-4 shrink-0 animate-spin text-muted" aria-hidden />}
          <span>{state === "running" ? "Asking Hyper-V." : text}</span>
        </div>
        {type && state !== "failed" && <p className="text-muted">{checkpointTypeText(type)}</p>}
        {low && <Alert tone="warn">The disk this checkpoint is kept on is nearly full. Free some space soon: Hyper-V pauses every virtual machine on a full disk.</Alert>}
      </div>
    </Dialog>
  );
}

interface NodeProps {
  device: Device;
  vm: VmDetail;
  checkpoint: { id: string; name: string; type?: string; hasChildren?: boolean };
  onClose: () => void;
}

/** Rename: tier 1, the new name; the checkpoint is found by its ID. */
export function RenameCheckpointDialog({ device, vm, checkpoint, onClose }: NodeProps) {
  const run = useCheckpointRun(device);
  const toast = useToast();
  const [name, setName] = useState(checkpoint.name);
  const changed = name.trim() !== "" && name !== checkpoint.name;
  return (
    <Dialog
      open
      onClose={onClose}
      title="Rename checkpoint"
      size="sm"
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button
            variant="primary"
            disabled={!changed || run.isPending}
            onClick={() =>
              run.mutate(
                { action: "hyperv.checkpoint_rename", params: { vmId: vm.id, vmName: vm.name, checkpointId: checkpoint.id, newName: name } },
                {
                  onSuccess: () => {
                    toast.success("Checkpoint renamed.");
                    onClose();
                  },
                },
              )
            }
          >
            Rename
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3">
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} autoComplete="off" maxLength={100} />
        {run.error && <Alert tone="danger">{run.error.message}</Alert>}
      </div>
    </Dialog>
  );
}

/**
 * Apply: tier 3. The VM goes back to the checkpoint and stops; with "save the current state" on (the default) a checkpoint of now is made
 * first, so nothing is lost. A Recovery checkpoint was made by a backup product: the dialog says so.
 */
export function ApplyCheckpointDialog({ device, vm, checkpoint, onClose }: NodeProps) {
  const run = useCheckpointRun(device);
  const toast = useToast();
  const [save, setSave] = useState(true);
  const [opId, setOpId] = useState(newOpId);
  const running = vm.state !== "off" && vm.state !== "saved";
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Go back to ${checkpoint.name}?`}
      confirmLabel="Go back"
      tone="danger"
      confirmText={checkpoint.name}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { action: "hyperv.checkpoint_apply", params: { vmId: vm.id, vmName: vm.name, checkpointId: checkpoint.id, checkpointName: checkpoint.name, saveCurrent: save, opId }, confirm: confirmText("hyperv.checkpoint_apply", checkpoint.name) },
          {
            onSuccess: () => {
              toast.success(`${vm.name}: ${STARTED_TEXT}`);
              onClose();
            },
            onError: () => setOpId(newOpId()),
          },
        )
      }
    >
      <div className="flex flex-col gap-3">
        <p>
          {vm.name} goes back to how it was at this checkpoint.
          {running ? " It is running now: it is turned off first, like pulling the plug, and what is not saved in it is lost." : ""} Changes made since then are
          lost, unless you save them first.
        </p>
        {checkpoint.type === "recovery" && <Alert tone="warn">{RECOVERY_WARNING}</Alert>}
        <label className="flex items-start gap-2">
          <input type="checkbox" className="mt-1" checked={save} onChange={(e) => setSave(e.target.checked)} />
          <span>Save the current state as a new checkpoint first, so you can come back to it.</span>
        </label>
        <p className="text-muted">{checkpointTypeText(vm.checkpointType)}</p>
      </div>
    </ConfirmDialog>
  );
}

/** Delete one checkpoint, or it and everything made after it (`subtree`). Hyper-V merges the disks afterwards, which can take a while and is never canceled. */
function DeleteDialog({ device, vm, checkpoint, subtree, onClose }: NodeProps & { subtree: boolean }) {
  const run = useCheckpointRun(device);
  const toast = useToast();
  const [opId, setOpId] = useState(newOpId);
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={subtree ? `Delete ${checkpoint.name} and every checkpoint after it?` : `Delete ${checkpoint.name}?`}
      confirmLabel={subtree ? "Delete them" : "Delete"}
      tone="danger"
      confirmText={checkpoint.name}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { action: "hyperv.checkpoint_delete", params: { vmId: vm.id, vmName: vm.name, checkpointId: checkpoint.id, checkpointName: checkpoint.name, subtree, opId }, confirm: confirmText("hyperv.checkpoint_delete", checkpoint.name) },
          {
            onSuccess: () => {
              toast.success(`${vm.name}: ${STARTED_TEXT}`);
              onClose();
            },
            onError: () => setOpId(newOpId()),
          },
        )
      }
    >
      <div className="flex flex-col gap-3">
        <p>
          {subtree ? "This deletes the checkpoint and all the checkpoints made after it." : "This deletes the checkpoint."} The restore point is lost for good.
          Hyper-V then merges the disks in the background, which can take a while and uses disk space until it ends. The merge is never canceled: stopping it
          half-way can damage the disks.
        </p>
        {checkpoint.type === "recovery" && <Alert tone="warn">{RECOVERY_WARNING}</Alert>}
      </div>
    </ConfirmDialog>
  );
}

export function DeleteCheckpointDialog(p: NodeProps) {
  return <DeleteDialog {...p} subtree={false} />;
}

export function DeleteSubtreeDialog(p: NodeProps) {
  return <DeleteDialog {...p} subtree />;
}
