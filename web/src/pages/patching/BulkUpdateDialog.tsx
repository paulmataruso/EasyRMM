import { useEffect, useState } from "react";
import { api, fieldError } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { PatchBulkOutcome } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, InlineError, TextareaField } from "../../components/ui";
import { plural } from "../../lib/format";
import { PATCH_KEYS } from "./PatchDialogs";
import type { UpdateScopeIds } from "./UpdateDialogs";

export type BulkUpdateAction = "hold" | "unhold" | "remove";

const COPY: Record<BulkUpdateAction, { title: string; button: string; done: string; text: string }> = {
  hold: {
    title: "Hold the chosen updates?",
    button: "Hold updates",
    done: "held",
    text: "Scheduled installs and installs of every missing update leave them out until the hold is released. Installing one by hand still installs it.",
  },
  unhold: {
    title: "Release the holds on the chosen updates?",
    button: "Release holds",
    done: "released",
    text: "Scheduled installs include them again.",
  },
  remove: {
    title: "Remove the chosen updates?",
    button: "Remove updates",
    done: "set to be removed",
    text: "Each is uninstalled from every device in scope where it is installed, and the device may need a restart.",
  },
};

/**
 * Holds, releases or removes the updates chosen on Patching → Updates in one step. EasyRMM checks permissions and writes
 * an audit record for each update; one that cannot be done is listed, and the others still are.
 */
export function BulkUpdateDialog({ action, updateIds, scope, onClose, onDone }: {
  action: BulkUpdateAction | null;
  updateIds: string[];
  scope: UpdateScopeIds;
  onClose: () => void;
  onDone: () => void;
}) {
  const toast = useToast();
  const [reason, setReason] = useState("");
  const [block, setBlock] = useState(false);
  const [hold, setHold] = useState(false);
  const [failed, setFailed] = useState<PatchBulkOutcome["results"]>([]);
  const mutation = useApiMutation(
    (a: BulkUpdateAction) =>
      api.post<PatchBulkOutcome>("/patching/updates/bulk", {
        action: a,
        updateIds,
        ...(scope.organizationId ? { organizationId: scope.organizationId } : {}),
        ...(a === "remove" ? { all: true, block, hold, ...(scope.siteId ? { siteId: scope.siteId } : {}) } : {}),
        ...(a !== "unhold" && reason.trim() ? { reason: reason.trim() } : {}),
      }),
    {
      invalidate: PATCH_KEYS,
      onSuccess: (r, a) => {
        if (r.succeeded > 0) toast.success(`${plural(r.succeeded, "update")} ${COPY[a].done}.`);
        const bad = r.results.filter((x) => !x.ok);
        setFailed(bad);
        if (bad.length === 0) {
          onClose();
          onDone();
        }
      },
    },
  );
  const reset = mutation.reset;
  useEffect(() => {
    if (action) {
      setReason("");
      setBlock(false);
      setHold(false);
      setFailed([]);
      reset();
    }
  }, [action, reset]);
  if (!action) return null;
  const c = COPY[action];
  const needsReason = action === "hold" || (action === "remove" && (block || hold));
  return (
    <Dialog
      open
      onClose={onClose}
      title={c.title}
      description={c.text}
      footer={
        <>
          <Button onClick={onClose} disabled={mutation.isPending}>
            {failed.length > 0 ? "Close" : "Cancel"}
          </Button>
          {failed.length === 0 && (
            <Button variant={action === "remove" ? "danger" : "primary"} loading={mutation.isPending} disabled={needsReason && reason.trim() === ""} onClick={() => mutation.mutate(action)}>
              {c.button}
            </Button>
          )}
        </>
      }
    >
      <div className="flex flex-col gap-4 text-sm">
        <p>{plural(updateIds.length, "update")} chosen.</p>
        {action === "remove" && (
          <label className="flex items-start gap-2.5">
            <input type="checkbox" className="mt-0.5 size-4 accent-accent" checked={block} onChange={(e) => setBlock(e.target.checked)} />
            <span>Also keep them from installing again on those devices (excluded there, with a reason)</span>
          </label>
        )}
        {action === "remove" && (
          <label className="flex items-start gap-2.5">
            <input
              type="checkbox"
              className="mt-0.5 size-4 accent-accent"
              checked={hold}
              disabled={!scope.organizationId}
              onChange={(e) => setHold(e.target.checked)}
            />
            <span>
              Also hold them in the organization, first, so the policy does not install them again
              {!scope.organizationId && <span className="block text-xs text-subtle">Choose an organization to hold them in.</span>}
            </span>
          </label>
        )}
        {needsReason && (
          <TextareaField
            label="Why"
            required
            rows={3}
            value={reason}
            onChange={(e) => setReason(e.target.value)}
            maxLength={500}
            error={fieldError(mutation.error, "reason")}
          />
        )}
        {failed.length > 0 && (
          <Alert tone="danger" title={`${plural(failed.length, "update")} not done`}>
            <ul className="space-y-0.5">
              {failed.map((f) => (
                <li key={f.id}>
                  <span className="font-mono text-xs">{f.id}</span>: {f.message || "The patching engine did not say why."}
                </li>
              ))}
            </ul>
          </Alert>
        )}
        <InlineError error={mutation.error} fields={["reason"]} />
      </div>
    </Dialog>
  );
}
