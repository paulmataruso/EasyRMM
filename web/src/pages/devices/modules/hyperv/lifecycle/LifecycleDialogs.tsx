import { useEffect, useRef, useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { CheckCircle2, CircleAlert, Loader2 } from "lucide-react";
import { ConfirmDialog, Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Button } from "../../../../../components/ui";
import { useUrlState } from "../../../../../lib/urlState";
import type { Device } from "../../../../../api/types";
import { confirmText, runWinmod } from "../../winmod";
import { enumText } from "../core/vmText";
import { refusalText } from "../refusals";
import type { VmRow } from "../types";
import type { VmDialogProps } from "../vmRegistry";
import type { LifecycleDef } from "./menu";

/** What a lifecycle script answers: the VM's row after the change, and whether it reached the state asked for. */
interface Changed {
  done: boolean;
  jobId?: string;
  row?: { state: string } | null;
}

/** What vm_delete answers. */
interface Deleted {
  done: boolean;
  deleted: string[];
  kept: { path: string; reason: string }[];
  folderRemoved: boolean;
  truncated: boolean;
}

const KEPT_WHY: Record<string, string> = {
  shared: "another virtual machine or checkpoint uses it",
  not_a_disk: "not a virtual disk file",
  path_refused: "in a folder EasyRMM does not delete from",
  missing: "not there any more",
  failed: "could not be deleted",
};

/** Runs one lifecycle action for one VM; a refusal comes back as the plain sentence of the refusal table. */
function useRun(device: Device) {
  const client = useQueryClient();
  return useMutation<unknown, Error, { def: LifecycleDef; vm: VmRow; extra?: Record<string, unknown> }>({
    mutationFn: async ({ def, vm, extra }) => {
      const params = { vmId: vm.id, vmName: vm.name, ...extra };
      const out = await runWinmod<unknown>(device.id, def.action, params, def.tier > 1 ? confirmText(def.action, vm.name) : undefined);
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
}

/** What a finished change says about the VM. */
function outcomeText(data: unknown): string {
  const c = (data ?? {}) as Changed;
  const state = c.row?.state ?? "";
  if (c.done) return state ? `Now ${enumText(state).toLowerCase()}.` : "Done.";
  return `Hyper-V is still working${state ? `: it is ${enumText(state).toLowerCase()}` : ""}. Follow it in Tasks.`;
}

interface Line {
  vm: VmRow;
  state: "waiting" | "running" | "ok" | "failed";
  text: string;
}

/**
 * A tier 1 action (start, save, pause, resume): no question, it runs when the dialog opens, one request per VM, each audited.
 * With a selection, every VM is its own request and its own line; a refusal on one does not stop the rest.
 */
export function QuickDialog({ def, device, vm, vms, onClose }: VmDialogProps & { def: LifecycleDef }) {
  const targets = vms && vms.length > 0 ? vms : [vm];
  const run = useRun(device);
  const [lines, setLines] = useState<Line[]>(() => targets.map((v) => ({ vm: v, state: "waiting", text: "" })));
  const started = useRef(false);
  const mutate = run.mutateAsync;
  useEffect(() => {
    if (started.current) return;
    started.current = true;
    void (async () => {
      for (const [i, v] of targets.entries()) {
        const set = (l: Partial<Line>) => setLines((all) => all.map((x, j) => (j === i ? { ...x, ...l } : x)));
        set({ state: "running" });
        try {
          set({ state: "ok", text: outcomeText(await mutate({ def, vm: v })) });
        } catch (e) {
          set({ state: "failed", text: e instanceof Error ? e.message : "The action failed." });
        }
      }
    })();
    // The list of targets is fixed for the life of the dialog: it runs once.
  }, []);
  const finished = lines.every((l) => l.state === "ok" || l.state === "failed");
  const title = targets.length === 1 ? `${def.label} ${targets[0]!.name}` : `${def.label} ${targets.length} virtual machines`;
  return (
    <Dialog open onClose={onClose} title={title} size="sm" footer={<Button variant="primary" onClick={onClose}>{finished ? "Close" : "Close, keep going"}</Button>}>
      <ul className="flex flex-col gap-2 text-sm" aria-live="polite">
        {lines.map((l) => (
          <li key={l.vm.id} className="flex items-start gap-2">
            {l.state === "ok" ? (
              <CheckCircle2 className="mt-0.5 size-4 shrink-0 text-ok" aria-hidden />
            ) : l.state === "failed" ? (
              <CircleAlert className="mt-0.5 size-4 shrink-0 text-danger" aria-hidden />
            ) : (
              <Loader2 className={`mt-0.5 size-4 shrink-0 text-muted ${l.state === "running" ? "animate-spin" : ""}`} aria-hidden />
            )}
            <span>
              <span className="font-medium">{l.vm.name}</span>
              {l.state === "waiting" ? " is waiting." : l.state === "running" ? " is being asked." : ` ${l.text}`}
            </span>
          </li>
        ))}
      </ul>
    </Dialog>
  );
}

const WHAT: Record<string, string> = {
  shutdown:
    "This asks the guest operating system to shut down, as if from its Start menu. Open applications are closed. If the guest does not finish within two minutes, the virtual machine is left as it is: EasyRMM never turns it off for you.",
  restart:
    "This asks the guest operating system to restart, as if from its Start menu. Open applications are closed. EasyRMM never turns the virtual machine off for you.",
  turn_off: "This cuts the power, like pulling the plug. Work that is not saved in the guest is lost, and its disks may need a check. Use Shut down when you can.",
  reset: "This restarts the virtual machine at once, like pressing the reset button. Work that is not saved in the guest is lost.",
};

/** A tier 2 or 3 action on one VM: its name typed to confirm; the console asks for the step-up by itself on tier 3. */
export function ConfirmedDialog({ def, device, vm, onClose }: VmDialogProps & { def: LifecycleDef }) {
  const run = useRun(device);
  const toast = useToast();
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`${def.label} ${vm.name}?`}
      confirmLabel={def.label}
      tone={def.tone === "danger" ? "danger" : "primary"}
      confirmText={vm.name}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { def, vm },
          {
            onSuccess: (data) => {
              toast.success(`${vm.name}: ${outcomeText(data)}`);
              onClose();
            },
          },
        )
      }
    >
      {WHAT[def.key]}
    </ConfirmDialog>
  );
}

/** Delete: the VM must be off. The disk files only this VM uses can go with it; the ISO files and shared parents never do. */
export function DeleteDialog({ def, device, vm, onClose }: VmDialogProps & { def: LifecycleDef }) {
  const run = useRun(device);
  const url = useUrlState();
  const [files, setFiles] = useState(false);
  const [result, setResult] = useState<Deleted | null>(null);
  if (result) {
    const back = () => {
      onClose();
      url.set({ vm: null, view: null });
    };
    return (
      <Dialog open onClose={back} title={`${vm.name} is deleted`} size="md" footer={<Button variant="primary" onClick={back}>Close</Button>}>
        <div className="flex flex-col gap-3 text-sm">
          <p>{files ? `${result.deleted.length} disk ${result.deleted.length === 1 ? "file was" : "files were"} deleted.` : "The disk files were left where they are."}</p>
          {result.deleted.length > 0 && <FileList title="Deleted" items={result.deleted.map((p) => ({ path: p, note: "" }))} />}
          {result.kept.length > 0 && <FileList title="Kept" items={result.kept.map((k) => ({ path: k.path, note: KEPT_WHY[k.reason] ?? k.reason }))} />}
          {result.truncated && <Alert tone="info">The lists show the first 200 files.</Alert>}
        </div>
      </Dialog>
    );
  }
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Delete ${vm.name}?`}
      confirmLabel="Delete"
      tone="danger"
      confirmText={vm.name}
      loading={run.isPending}
      error={run.error}
      onConfirm={() => run.mutate({ def, vm, extra: { deleteFiles: files } }, { onSuccess: (data) => setResult(data as Deleted) })}
    >
      <div className="flex flex-col gap-3">
        <p>This removes the virtual machine from Hyper-V. It cannot be undone.</p>
        <label className="flex items-start gap-2">
          <input type="checkbox" className="mt-1" checked={files} onChange={(e) => setFiles(e.target.checked)} />
          <span>
            Also delete the disk files that only this virtual machine uses, including its checkpoint disks. Disks that another virtual machine or checkpoint
            uses, and ISO files, are never deleted. A disk that has an unattached child outside the usual folders cannot be seen, so it is not protected.
          </span>
        </label>
      </div>
    </ConfirmDialog>
  );
}

function FileList({ title, items }: { title: string; items: { path: string; note: string }[] }) {
  return (
    <div>
      <h3 className="mb-1 text-xs font-medium text-muted">{title}</h3>
      <ul className="max-h-48 overflow-y-auto rounded-md border border-line px-2 py-1 font-mono text-xs">
        {items.map((i) => (
          <li key={i.path} className="break-all py-0.5">
            {i.path}
            {i.note && <span className="font-sans text-muted"> ({i.note})</span>}
          </li>
        ))}
      </ul>
    </div>
  );
}
