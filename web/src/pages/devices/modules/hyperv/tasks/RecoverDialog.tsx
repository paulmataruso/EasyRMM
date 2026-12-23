import { useRef, useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api } from "../../../../../api/client";
import { pathKey } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { ConfirmDialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert } from "../../../../../components/ui";
import { confirmText, readModule, runWinmod } from "../../winmod";
import { refusalText } from "../refusals";
import { rollbackConfirm, subjectOf, type HvOperation } from "./operations";

/** How often the record of the roll back is looked at, and for how long, before the person is asked to try again. */
export const RECOVER_POLL_MS = 3_000;
export const RECOVER_WAIT_MS = 5 * 60_000;

const sleep = (ms: number) => new Promise((resolve) => window.setTimeout(resolve, ms));

/**
 * Waits for the server's record to say the roll back ended. The server settles it from the host's journal, which this also asks to be read
 * so that it does not wait for the server's own next look.
 */
async function waitRolledBack(shownOn: string, op: HvOperation, pollMs: number): Promise<void> {
  const until = Date.now() + RECOVER_WAIT_MS;
  while (Date.now() < until) {
    await readModule(op.deviceId, "hyperv.op_status", {}, { maxAgeSeconds: 5 }).catch(() => undefined);
    const list = await api.get<{ items: HvOperation[] }>(`/devices/${shownOn}/hyperv/operations`);
    const now = list.items.find((o) => o.id === op.id);
    if (now?.state === "rolled_back") return;
    // A later epoch that is interrupted again (or ended any other way) is a roll back that did not finish.
    if (now && now.epoch > op.epoch && now.state !== "running") {
      throw new Error(`The roll back did not finish, so nothing was canceled on the primary. ${now.safeState?.text ?? ""} Look at it in Tasks and choose Recover again.`);
    }
    await sleep(pollMs);
  }
  throw new Error("The roll back has not finished yet, so nothing was canceled on the primary. Follow it in Tasks; when it has ended, cancel the failover in the primary's Replication view.");
}

/**
 * Recover of a stranded switch-over: two requests, each its own, audited and checked by the server as ever. First the replica host rolls the
 * failover back, and only once that has ended the primary cancels its preparation and goes on as before.
 */
export function RecoverDialog({ device, op, onClose, pollMs = RECOVER_POLL_MS }: { device: Device; op: HvOperation; onClose: () => void; pollMs?: number }) {
  const client = useQueryClient();
  const toast = useToast();
  const subject = subjectOf(op);
  const [start, setStart] = useState(true);
  const [stage, setStage] = useState<"rollback" | "cancel">("rollback");
  // The roll back is done once: a refused cancel is tried again on its own, with a new operation ID.
  const rolledBack = useRef(false);
  const run = useMutation<void, Error, void>({
    mutationFn: async () => {
      if (!rolledBack.current) {
        const out = await runWinmod(op.deviceId, "hyperv.op_rollback", { opId: op.id, epoch: op.epoch, vmName: subject }, rollbackConfirm(op));
        if (out.failure) throw new Error(refusalText(out.failure));
        if (out.lost) throw new Error(out.lost);
        await waitRolledBack(device.id, op, pollMs);
        rolledBack.current = true;
        setStage("cancel");
      }
      const action = "hyperv.replica_failover_planned";
      const out = await runWinmod(
        op.peerDeviceIds[0]!,
        action,
        { opId: crypto.randomUUID(), vmId: op.vmId, vmName: subject, peerDeviceId: op.deviceId, mode: "cancel", startAfter: start },
        confirmText(action, subject),
      );
      if (out.failure) throw new Error(`The failover is rolled back on the replica host, but the primary did not cancel: ${refusalText(out.failure)}`);
      if (out.lost) throw new Error(out.lost);
    },
    onSuccess: () => {
      toast.success("Rolled back, and the failover is being canceled on the primary. Follow it in Tasks.");
      onClose();
    },
    onSettled: () => {
      void client.invalidateQueries({ queryKey: pathKey(`/devices/${device.id}/hyperv/operations`) });
      for (const id of [op.deviceId, op.peerDeviceIds[0]!]) void client.invalidateQueries({ queryKey: ["winmod", id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") });
    },
  });
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Recover the switch-over of ${subject}?`}
      confirmLabel={rolledBack.current ? "Try the cancel again" : "Recover"}
      tone="danger"
      confirmText={subject}
      loading={run.isPending}
      error={run.error}
      onConfirm={() => run.mutate()}
    >
      <p className="mb-2">
        The switch-over stopped half way: {op.hostName} has begun to take over {subject}, and the primary is off and prepared. Recover does two things, each checked by the server:
      </p>
      <ol className="mb-2 list-decimal pl-5">
        <li>Roll back the failover on {op.hostName}, so that it is a replica again.</li>
        <li>Cancel the failover on the primary, so that {subject} is its own again and replication goes on.</li>
      </ol>
      <label className="flex items-center gap-2 text-sm">
        <input type="checkbox" checked={start} onChange={(e) => setStart(e.target.checked)} /> Start the virtual machine on the primary again
      </label>
      {run.isPending && (
        <Alert tone="info" className="mt-2">
          {stage === "rollback" ? "Rolling back on the replica host. This can take a minute; keep this window open." : "Canceling the failover on the primary."}
        </Alert>
      )}
    </ConfirmDialog>
  );
}
