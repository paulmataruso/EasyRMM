import { useEffect, useId, useState } from "react";
import { Trash2 } from "lucide-react";
import { api } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { DevicesBulkRemovalOutcome } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, InlineError, Input } from "../../components/ui";
import { plural } from "../../lib/format";

/** What a person types to confirm: the count, so that a list that changed under them is noticed. */
export const bulkRemoveWord = (n: number) => `remove ${n}`;

/**
 * Removes the chosen devices (ADR-0050): each is asked to uninstall its agents and is deleted when it confirms, or, with
 * "without waiting", deleted at once. Needs a second factor (the console asks for it) and a typed confirmation. A device
 * that cannot be removed is listed with the reason; the others still are.
 */
export function BulkRemoveDialog({ open, onClose, devices, skipped = 0, onDone }: {
  open: boolean;
  onClose: () => void;
  devices: { id: string; name: string }[];
  /** How many chosen devices the person may not remove: they are left out. */
  skipped?: number;
  onDone?: () => void;
}) {
  const toast = useToast();
  const inputId = useId();
  const [force, setForce] = useState(false);
  const [typed, setTyped] = useState("");
  const [failed, setFailed] = useState<DevicesBulkRemovalOutcome["results"]>([]);
  useEffect(() => {
    if (open) {
      setForce(false);
      setTyped("");
      setFailed([]);
    }
  }, [open]);
  const word = bulkRemoveWord(devices.length);
  const run = useApiMutation(() => api.post<DevicesBulkRemovalOutcome>("/devices/bulk-removal", { deviceIds: devices.map((d) => d.id), force }), {
    invalidate: ["/devices", "/audit"],
    onSuccess: (r) => {
      const parts = [r.removed > 0 && `${plural(r.removed, "device")} removed`, r.asked > 0 && `${plural(r.asked, "device")} asked to uninstall`].filter(Boolean);
      if (parts.length > 0) toast.success(`${parts.join("; ")}.`);
      const bad = r.results.filter((x) => !x.ok);
      setFailed(bad);
      if (bad.length === 0) {
        onClose();
        onDone?.();
      }
    },
  });
  const names = new Map(devices.map((d) => [d.id, d.name]));
  const done = failed.length > 0;
  return (
    <Dialog
      open={open}
      onClose={onClose}
      title={`Remove ${plural(devices.length, "device")}?`}
      description="Each device's agents uninstall themselves, with MeshAgent and the EasyPatch agent, and EasyRMM removes the device when its agent confirms."
      footer={
        <>
          <Button onClick={onClose} disabled={run.isPending}>
            {done ? "Close" : "Cancel"}
          </Button>
          {!done && (
            <Button
              variant="danger"
              icon={<Trash2 className="size-4" aria-hidden />}
              loading={run.isPending}
              disabled={typed.trim() !== word || devices.length === 0}
              onClick={() => run.mutate(undefined)}
            >
              {force ? "Remove now" : "Remove devices"}
            </Button>
          )}
        </>
      }
    >
      <div className="space-y-3 text-sm">
        {!done && (
          <>
            <ul className="max-h-40 list-disc overflow-auto pl-5">
              {devices.map((d) => (
                <li key={d.id}>{d.name}</li>
              ))}
            </ul>
            {skipped > 0 && <p className="text-muted">{plural(skipped, "chosen device")} you may not remove {skipped === 1 ? "is" : "are"} left out.</p>}
            <p className="text-muted">
              Their alerts, inventory, metrics, script history, documentation pages and files are deleted with them; the audit log keeps what happened.
            </p>
            <label className="flex items-start gap-2">
              <input type="checkbox" className="mt-1" checked={force} onChange={(e) => setForce(e.target.checked)} />
              <span>
                Remove them now, without waiting for their agents. An agent that checks in within 90 days is told to uninstall itself then.
              </span>
            </label>
            <div className="flex flex-col gap-1">
              <label htmlFor={inputId} className="text-xs text-muted">
                Type <strong className="font-mono text-fg">{word}</strong> to confirm
              </label>
              <Input id={inputId} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
            </div>
          </>
        )}
        {done && (
          <Alert tone="danger" title={`${plural(failed.length, "device")} not removed`}>
            <ul className="space-y-0.5">
              {failed.map((f) => (
                <li key={f.id}>
                  {f.name || names.get(f.id) || f.id}: {f.message || "EasyRMM did not say why."}
                </li>
              ))}
            </ul>
          </Alert>
        )}
        <InlineError error={run.error} />
      </div>
    </Dialog>
  );
}
