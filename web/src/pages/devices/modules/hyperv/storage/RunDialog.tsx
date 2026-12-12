import { useState, type FormEvent, type ReactNode } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { CheckCircle2 } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Button, InlineError, TextField } from "../../../../../components/ui";
import { confirmText, runWinmod } from "../../winmod";
import { OFFLINE_REASON } from "../core/parts";
import { refusalText } from "../refusals";

/** What a dialog asks the host: the action, its parameters and, for a tier 2 or 3 action, the name the person types. */
export interface RunSpec {
  action: string;
  params: Record<string, unknown>;
  /** The subject of the typed confirmation: the disk's path, or the VM's name. Absent for a tier 1 action. */
  subject?: string;
}

const newOpId = () => crypto.randomUUID();

/** Runs one action; a refusal comes back as the plain sentence of the refusal table, and the cached Hyper-V reads are dropped. */
function useRun(device: Device) {
  const client = useQueryClient();
  return useMutation<unknown, Error, RunSpec>({
    mutationFn: async ({ action, params, subject }) => {
      const out = await runWinmod<unknown>(device.id, action, params, subject !== undefined ? confirmText(action, subject) : undefined);
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
}

/**
 * The one dialog of every disk action. `build` makes the request from the operation's ID: the console makes one ID per dialog, and a new
 * one after any refusal, so the same ID never starts the work twice (contract section 3). A tier 2 or 3 action has the person type its
 * subject; the console asks for the step-up of a tier 3 action by itself. An operation answers at once: Hyper-V does the work and Tasks
 * follows it, which the dialog says.
 */
export function RunDialog({
  title,
  description,
  children,
  label,
  valid = true,
  danger = false,
  offline = false,
  operation = false,
  device,
  build,
  onClose,
}: {
  title: string;
  description?: string;
  children?: ReactNode;
  label: string;
  valid?: boolean;
  danger?: boolean;
  /** The computer does not check in: a change cannot be started. */
  offline?: boolean;
  /** The action starts a Hyper-V operation (it carries opId). */
  operation?: boolean;
  device: Device;
  build: (opId: string) => RunSpec;
  onClose: () => void;
}) {
  const run = useRun(device);
  const [opId, setOpId] = useState(newOpId);
  const [typed, setTyped] = useState("");
  const [done, setDone] = useState<string | null>(null);
  const spec = build(opId);
  const needsName = spec.subject !== undefined;
  const typedOk = !needsName || typed.trim() === spec.subject;
  function submit(e: FormEvent) {
    e.preventDefault();
    if (!valid || !typedOk || offline || run.isPending) return;
    run.mutate(spec, {
      onSuccess: () => setDone(operation ? "Started. Hyper-V does the work; follow it in Tasks." : "Done."),
      onError: () => setOpId(newOpId()),
    });
  }
  if (done !== null) {
    return (
      <Dialog open onClose={onClose} title={title} size="sm" footer={<Button variant="primary" onClick={onClose}>Close</Button>}>
        <p className="flex items-start gap-2 text-sm" aria-live="polite">
          <CheckCircle2 className="mt-0.5 size-4 shrink-0 text-ok" aria-hidden />
          <span>{done}</span>
        </p>
      </Dialog>
    );
  }
  return (
    <Dialog open onClose={onClose} title={title} description={description}>
      <form onSubmit={submit} className="flex flex-col gap-3">
        {children}
        {needsName && (
          <TextField
            label={
              <>
                Type <strong className="break-all">{spec.subject}</strong> to confirm
              </>
            }
            value={typed}
            onChange={(e) => setTyped(e.target.value)}
            autoComplete="off"
          />
        )}
        {offline && <p className="text-sm text-muted">{OFFLINE_REASON}</p>}
        <InlineError error={run.error} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose} disabled={run.isPending}>Cancel</Button>
          <Button type="submit" variant={danger ? "danger" : "primary"} loading={run.isPending} disabled={!valid || !typedOk || offline}>
            {label}
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
