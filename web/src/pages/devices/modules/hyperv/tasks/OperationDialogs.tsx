import { useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api } from "../../../../../api/client";
import { pathKey } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { ConfirmDialog, Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Button } from "../../../../../components/ui";
import { formatSize } from "../../../../../lib/format";
import { confirmText, runWinmod, useWinmodRead } from "../../winmod";
import { useWarmTpm } from "../guardian/tpm";
import { refusalText } from "../refusals";
import { closeConfirm, currentJob, resumeConfirm, rollbackConfirm, subjectOf, type HvOperation, type OpAction } from "./operations";
import { RecoverDialog } from "./RecoverDialog";
import { CLUSTER_MOVE, KIND_CLUSTER_RECEIVE, MOVE_SEND, pairOf } from "../migrate/move";

/** The key every list of operations of the device is read under. */
export const opsPath = (deviceId: string) => `/devices/${deviceId}/hyperv/operations`;

/** The host an action goes to: the one that keeps the record's journal, which is not the page's host for a record listed through its peer. */
interface Host {
  id: string;
  name: string;
}

/**
 * Runs an action of an operation on the record's host and throws the plain sentence when the host or the server refuses it. The page's own list
 * is read again too, since it lists the record of a peer.
 */
function useControl(host: Host, shownOn: string) {
  const client = useQueryClient();
  return useMutation<unknown, Error, { action: string; params: Record<string, unknown>; confirm: string }>({
    mutationFn: async ({ action, params, confirm }) => {
      const out = await runWinmod<unknown>(host.id, action, params, confirm);
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onSettled: () => {
      for (const id of new Set([host.id, shownOn])) {
        void client.invalidateQueries({ queryKey: pathKey(opsPath(id)) });
        void client.invalidateQueries({ queryKey: ["winmod", id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") });
      }
    },
  });
}

/** The dialog of one action of a record: the same tiers as every other Hyper-V change (typed name; tier 3 asks the step-up by itself). */
// A record listed through its peer is acted on at the host that keeps it: the page's host has no journal entry for it. Whether that host
// answers is not known here, so only the page's own records offer the close for a host that is away.
export function OperationDialog({ device, op, which, offline, onClose }: { device: Device; op: HvOperation; which: OpAction["key"]; offline: boolean; onClose: () => void }) {
  if (which === "leftovers") return <LeftoversDialog device={device} onClose={onClose} />;
  if (which === "recover") return <RecoverDialog device={device} op={op} onClose={onClose} />;
  const host: Host = op.deviceId && op.deviceId !== device.id ? { id: op.deviceId, name: op.deviceName || "the other host" } : device;
  const props = { host, shownOn: device.id, op, onClose };
  if (which === "close") return <CloseDialog {...props} offline={offline && host.id === device.id} />;
  if (which === "release") return <ReleaseDialog {...props} />;
  if (which === "move_now") return <MoveNowDialog {...props} />;
  if (which === "cancel_move") return <CancelMoveDialog {...props} />;
  if (which === "cancel") return <CancelDialog {...props} />;
  if (which === "endcopy") return <EndCopyDialog {...props} />;
  return <ResumeRollbackDialog {...props} rollback={which === "rollback"} />;
}

interface RecordProps {
  host: Host;
  shownOn: string;
  op: HvOperation;
  onClose: () => void;
}

function Why({ op, host, shownOn }: { op: HvOperation; host: Host; shownOn: string }) {
  return (
    <>
      {host.id !== shownOn && <p className="mb-2">This operation is kept by {host.name}, so the action is sent there.</p>}
      {op.safeState?.text ? <p className="mb-2">{op.safeState.text}</p> : null}
    </>
  );
}

function ResumeRollbackDialog({ host, shownOn, op, rollback, onClose }: RecordProps & { rollback: boolean }) {
  const run = useControl(host, shownOn);
  const toast = useToast();
  const action = rollback ? "hyperv.op_rollback" : "hyperv.op_resume";
  const subject = subjectOf(op);
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`${rollback ? "Roll back" : "Resume"} the operation on ${subject}?`}
      confirmLabel={rollback ? "Roll back" : "Resume"}
      tone={rollback ? "danger" : "primary"}
      confirmText={subject}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { action, params: { opId: op.id, epoch: op.epoch, vmName: subject }, confirm: rollback ? rollbackConfirm(op) : resumeConfirm(op) },
          {
            onSuccess: () => {
              toast.success(rollback ? "Rolling back. Follow it in Tasks." : "Resumed. Follow it in Tasks.");
              onClose();
            },
          },
        )
      }
    >
      <Why op={op} host={host} shownOn={shownOn} />
      <p>
        {rollback
          ? "Roll back undoes what the operation did, from the safe state above. Nothing is deleted that a virtual machine uses, and a checkpoint made for this operation is kept."
          : "Resume carries on from the safe state above. A step that was writing a file starts again from nothing: a file that was not seen to finish is never used."}
      </p>
    </ConfirmDialog>
  );
}

function CancelDialog({ host, shownOn, op, onClose }: RecordProps) {
  const run = useControl(host, shownOn);
  const toast = useToast();
  const job = currentJob(op) ?? "";
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Cancel this job?"
      confirmLabel="Cancel the job"
      tone="danger"
      confirmText={job}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { action: "hyperv.job_cancel", params: { jobId: job, opId: op.id, epoch: op.epoch }, confirm: confirmText("hyperv.job_cancel", job) },
          {
            onSuccess: (data) => {
              const out = ((data ?? {}) as { outcome?: string }).outcome;
              toast.success(out === "canceled" ? "The job was canceled." : out === "finished_first" ? "The job finished before the cancel took effect." : "Hyper-V accepted the cancel. It may take a moment.");
              onClose();
            },
          },
        )
      }
    >
      <Why op={op} host={host} shownOn={shownOn} />
      <p>Only this job is canceled, and only because you asked. Type the job&apos;s ID to confirm.</p>
    </ConfirmDialog>
  );
}

function CloseDialog({ host, shownOn, op, offline, onClose }: RecordProps & { offline: boolean }) {
  const run = useControl(host, shownOn);
  const client = useQueryClient();
  const toast = useToast();
  const subject = subjectOf(op);
  // A host that does not answer: the server closes the record alone, and marks the host's entry when it comes back.
  const away = useMutation<unknown, Error, void>({
    mutationFn: () => api.post(`/hyperv/operations/${op.id}/close-offline`, { confirm: closeConfirm(op), epoch: op.epoch }),
    onSettled: () => void client.invalidateQueries({ queryKey: pathKey(opsPath(shownOn)) }),
  });
  const done = () => {
    toast.success("The operation is closed. Nothing was changed on the host or the virtual machine.");
    onClose();
  };
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Close the operation on ${subject}?`}
      confirmLabel="Close it"
      tone="danger"
      confirmText={subject}
      loading={run.isPending || away.isPending}
      error={run.error ?? away.error}
      onConfirm={() =>
        offline
          ? away.mutate(undefined, { onSuccess: done })
          : run.mutate({ action: "hyperv.op_close", params: { opId: op.id, epoch: op.epoch, vmName: subject }, confirm: closeConfirm(op) }, { onSuccess: done })
      }
    >
      <Why op={op} host={host} shownOn={shownOn} />
      <p>
        Closing only ends EasyRMM&apos;s record and its hold on restarts. It changes no virtual machine, file, job or task. Look at the host before you close: a
        virtual machine may still be off, or a partial file may be left. Leftovers lists what can be deleted.
      </p>
      {offline && <Alert tone="info" className="mt-2">The host is not answering. The record is closed here, and the host&apos;s own entry is marked the next time it answers.</Alert>}
    </ConfirmDialog>
  );
}

/** Ends a guardian copy that waits for its envelope (hyperv.op_pair_end, tier 1): the host deletes its one-time key and adds nothing. */
function EndCopyDialog({ host, shownOn, op, onClose }: RecordProps) {
  const run = useControl(host, shownOn);
  const toast = useToast();
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Cancel the copy of the guardian?"
      confirmLabel="Cancel the copy"
      tone="danger"
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { action: "hyperv.op_pair_end", params: { opId: op.id, epoch: op.epoch }, confirm: "" },
          {
            onSuccess: () => {
              toast.success(`The copy was canceled. ${host.name} deleted its one-time key.`);
              onClose();
            },
          },
        )
      }
    >
      <Why op={op} host={host} shownOn={shownOn} />
      <p>
        {host.name} stops waiting for the guardian and deletes the one-time key it made for it. Nothing is added. A guardian that was added already stays; the host refuses the cancel then.
      </p>
    </ConfirmDialog>
  );
}

function ReleaseDialog({ host, shownOn, op, onClose }: RecordProps) {
  const run = useControl(host, shownOn);
  const toast = useToast();
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Release the hold on restarts?"
      confirmLabel="Release the hold"
      tone="danger"
      confirmText={host.name}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { action: "hyperv.hold_release", params: { opId: op.id, device: host.name }, confirm: confirmText("hyperv.hold_release", host.name) },
          {
            onSuccess: () => {
              toast.success("The hold is released. Restarts and shutdowns that were held wait for you to confirm them.");
              onClose();
            },
          },
        )
      }
    >
      {host.id !== shownOn && <p className="mb-2">This operation is kept by {host.name}, so the release is sent there.</p>}
      <p>
        While this operation is open, restarts, shutdowns, installs and updates of {host.name} wait, so that the computer is not restarted in the middle of it.
        Release the hold only when you are sure no virtual machine file is being written. The operation stays open.
      </p>
    </ConfirmDialog>
  );
}

/**
 * Starts the send of a move whose receive waits here (the browser closed after the move was confirmed, ADR-0115 section 10). It goes to the
 * source host, binds to this receive by its ID, and asks for the VM's name typed once more and the step-up, as the wizard does.
 */
function MoveNowDialog({ host, op, onClose }: RecordProps) {
  const source = op.peerDeviceIds[0] ?? "";
  const run = useControl({ id: source, name: "the source host" }, host.id);
  const toast = useToast();
  const pair = pairOf(op);
  const vm = op.vmName ?? "";
  // A role's move keeps what the two halves were bound to in the receive's record; a move between hosts keeps the folder.
  const cluster = op.kind === KIND_CLUSTER_RECEIVE;
  const action = cluster ? CLUSTER_MOVE : MOVE_SEND;
  const bound = cluster ? { groupId: pair.bind?.groupId ?? "", type: pair.bind?.type ?? "" } : { path: pair.bind?.path ?? "" };
  // The server decides a role's move from each node's recent read of the cluster and from the source's read of the TPM.
  useWinmodRead(source, "hyperv.cluster_status", {}, cluster && source !== "", 60);
  useWinmodRead(host.id, "hyperv.cluster_status", {}, cluster, 60);
  useWarmTpm(source, host.id, op.vmId ?? "", cluster, false);
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Move ${vm} to ${host.name} now?`}
      confirmLabel="Move now"
      confirmText={vm}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          {
            action,
            params: { vmId: op.vmId, vmName: vm, peerDeviceId: host.id, ...bound, pairOpId: op.id, opId: pair.pairOpId },
            confirm: confirmText(action, vm),
          },
          {
            onSuccess: () => {
              toast.success(`Moving ${vm}. Follow it in Tasks on both hosts.`);
              onClose();
            },
          },
        )
      }
    >
      <p>
        {host.name} is ready for {vm} and holds restarts. The source host checks everything again before the move starts; if anything fails before Hyper-V hands it
        over, {vm} stays where it is.
      </p>
    </ConfirmDialog>
  );
}

/**
 * Releases a receive that waits for a move that is not wanted any more (tier 1, as the server's own release): the folder it made is then
 * listed in Leftovers.
 */
function CancelMoveDialog({ host, shownOn, op, onClose }: RecordProps) {
  const run = useControl(host, shownOn);
  const toast = useToast();
  const vm = op.vmName ?? "";
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Cancel the move of ${vm} to ${host.name}?`}
      confirmLabel="Cancel the move"
      tone="danger"
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { action: "hyperv.op_pair_end", params: { opId: op.id, epoch: op.epoch }, confirm: "" },
          {
            onSuccess: () => {
              toast.success(`${host.name} no longer waits for ${vm}.`);
              onClose();
            },
          },
        )
      }
    >
      <p>
        {host.name} stops waiting for {vm} and no longer holds restarts. {vm} stays where it is. A host refuses this once the virtual machine has arrived.
      </p>
    </ConfirmDialog>
  );
}

interface Leftover {
  opId: string;
  outputIndex: number;
  kind: string;
  path: string;
  sizeBytes: number | null;
  reason: string;
  deletable: boolean;
  refusal: string | null;
  /** The other operations that left the same path. */
  also?: { opId: string; outputIndex: number }[];
}

const LEFTOVER_WHY: Record<string, string> = {
  in_use: "A virtual machine, checkpoint or disk uses it.",
  in_shared_folder: "It is in a shared folder, so another computer may use it.",
  in_use_remote: "A file in it is open from another computer.",
  csv_delete_refused: "It is on a cluster volume: delete it by hand.",
  unknown_files: "The folder holds files EasyRMM does not know.",
  vhd_is_parent: "It is the parent of another disk.",
  export_on_share: "It is on a share, where EasyRMM cannot tell whether another computer uses a file in it, so it is not deleted from here.",
  export_changed: "The folder holds files the export did not write, or files changed since, so it is not deleted.",
  export_unrecorded: "It was made before EasyRMM kept a list of an export's files, so it cannot tell what is safe to delete.",
  path_refused: "The folder is in a place EasyRMM does not delete from.",
  peer_inventory_stale: "Not yet: not every Hyper-V host's virtual machines have been read since. The server reads them by itself; an offline host is read when it is back.",
};

/** What an operation may have left on the host, and which of it is safe to delete: each file is checked again just before it goes. */
function LeftoversDialog({ device, onClose }: { device: Device; onClose: () => void }) {
  const read = useWinmodRead<{ leftovers: Leftover[]; truncated: boolean }>(device.id, "hyperv.leftovers_list", {});
  const run = useControl(device, device.id);
  const toast = useToast();
  const [picked, setPicked] = useState<Set<string>>(new Set());
  const [confirming, setConfirming] = useState(false);
  const items = read.data?.data?.leftovers ?? [];
  const key = (l: Leftover) => `${l.opId}:${l.outputIndex}`;
  // A path several operations left is one row; its delete names every one of them, so that all are settled.
  const refs = (l: Leftover) => [l, ...(l.also ?? [])].map((r) => `${r.opId}:${r.outputIndex}`);
  const chosen = items.filter((l) => picked.has(key(l)));
  const count = chosen.reduce((n, l) => n + refs(l).length, 0);
  const failure = read.data?.failure;
  if (confirming) {
    return (
      <ConfirmDialog
        open
        onClose={() => setConfirming(false)}
        title={`Delete ${picked.size} leftover${picked.size === 1 ? "" : "s"}?`}
        confirmLabel="Delete"
        tone="danger"
        confirmText={device.name}
        loading={run.isPending}
        error={run.error}
        onConfirm={() =>
          run.mutate(
            {
              action: "hyperv.leftovers_delete",
              params: {
                opId: crypto.randomUUID(),
                device: device.name,
                items: chosen.flatMap(refs).join(","),
              },
              confirm: confirmText("hyperv.leftovers_delete", device.name),
            },
            {
              onSuccess: (data) => {
                const out = (data ?? {}) as { deleted?: { opId: string; outputIndex: number }[]; kept?: unknown[] };
                const gone = new Set((out.deleted ?? []).map((d) => `${d.opId}:${d.outputIndex}`));
                const kept = (out.kept?.length ?? 0) === 0 ? 0 : chosen.filter((l) => !refs(l).some((r) => gone.has(r))).length;
                toast.success(kept > 0 ? `Deleted. ${kept} ${kept === 1 ? "item was" : "items were"} kept; open Leftovers to see why.` : "Deleted.");
                onClose();
              },
            },
          )
        }
      >
        <p>Each file is checked again just before it is deleted, and one that a virtual machine or another computer uses is kept. Type the computer&apos;s name to confirm.</p>
      </ConfirmDialog>
    );
  }
  return (
    <Dialog
      open
      onClose={onClose}
      title="Leftovers"
      size="lg"
      footer={
        <>
          <Button onClick={onClose}>Close</Button>
          {count > 50 && <span className="mr-auto text-sm text-danger">At most 50 at a time.</span>}
          <Button variant="danger" disabled={picked.size === 0 || count > 50} onClick={() => setConfirming(true)}>
            Delete {picked.size > 0 ? picked.size : ""}…
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        <p>Files and folders an operation made and did not use, such as a half-written copy, and the folders of finished exports. Nothing a virtual machine uses is listed as deletable.</p>
        {failure && <Alert tone="warn">{refusalText(failure)}</Alert>}
        {!failure && read.isPending && <p className="text-muted">Reading the host…</p>}
        {!failure && !read.isPending && items.length === 0 && <p className="text-muted">Nothing is left behind.</p>}
        <ul className="flex flex-col gap-2">
          {items.map((l) => (
            <li key={key(l)} className="rounded-md border border-line p-2">
              <label className="flex items-start gap-2">
                <input
                  type="checkbox"
                  className="mt-1"
                  disabled={!l.deletable}
                  checked={picked.has(key(l))}
                  onChange={(e) =>
                    setPicked((s) => {
                      const next = new Set(s);
                      if (e.target.checked) next.add(key(l));
                      else next.delete(key(l));
                      return next;
                    })
                  }
                />
                <span className="min-w-0">
                  <span className="block break-all font-mono text-xs">{l.path}</span>
                  <span className="text-muted">
                    {l.sizeBytes ? `${formatSize(l.sizeBytes)}. ` : ""}
                    {l.deletable ? l.reason : l.kind === "export" ? `${l.reason} ${LEFTOVER_WHY[l.refusal ?? ""] ?? ""}` : (LEFTOVER_WHY[l.refusal ?? ""] ?? l.reason)}
                  </span>
                  {l.also?.length ? (
                    <span className="block break-all text-muted">
                      Left by {l.also.length + 1} operations: {[l, ...l.also].map((r) => r.opId.slice(0, 8)).join(", ")}.
                    </span>
                  ) : null}
                </span>
              </label>
            </li>
          ))}
        </ul>
      </div>
    </Dialog>
  );
}
