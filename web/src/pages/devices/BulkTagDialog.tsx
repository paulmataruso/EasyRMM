import { useState } from "react";
import { Tag as TagIcon } from "lucide-react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { PatchBulkOutcome, PatchTagList } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, EmptyState, ErrorState, InlineError, Spinner } from "../../components/ui";
import { plural } from "../../lib/format";
import { TagChip } from "../patching/Tags";

type Change = "" | "add" | "remove";

/**
 * Gives or takes tags on the chosen devices at once. Each device keeps its other own tags, and tags it has through its
 * site or organization are not changed here. A device that cannot be changed is listed; the others still are.
 */
export function BulkTagDialog({ open, onClose, devices, onDone }: {
  open: boolean;
  onClose: () => void;
  devices: { id: string; name: string }[];
  onDone?: () => void;
}) {
  const toast = useToast();
  const all = useApi<PatchTagList>(open ? "/patching/tags" : null);
  const [changes, setChanges] = useState<Record<string, Change>>({});
  const [failed, setFailed] = useState<{ id: string; message?: string }[]>([]);
  const ids = (c: Change) => Object.entries(changes).filter(([, v]) => v === c).map(([k]) => k);
  const names = new Map(devices.map((d) => [d.id, d.name]));
  const save = useApiMutation(
    () => api.post<PatchBulkOutcome>("/devices/bulk-tag", { deviceIds: devices.map((d) => d.id), addTags: ids("add"), removeTags: ids("remove") }),
    {
      invalidate: ["/patching", "/audit"],
      onSuccess: (r) => {
        if (r.succeeded > 0) toast.success(`Tags changed on ${plural(r.succeeded, "device")}.`);
        const bad = r.results.filter((x) => !x.ok);
        setFailed(bad);
        if (bad.length === 0) {
          close();
          onDone?.();
        }
      },
    },
  );
  const close = () => {
    setChanges({});
    setFailed([]);
    save.reset();
    onClose();
  };
  const nothing = ids("add").length + ids("remove").length === 0;
  return (
    <Dialog
      open={open}
      onClose={close}
      title={`Tag ${plural(devices.length, "device")}`}
      description="Give or take tags on every chosen device. A tag's policy applies to the devices that have it."
      footer={
        <>
          <Button onClick={close} disabled={save.isPending}>
            {failed.length > 0 ? "Close" : "Cancel"}
          </Button>
          {failed.length === 0 && (
            <Button variant="primary" loading={save.isPending} disabled={nothing || !all.data} onClick={() => save.mutate(undefined)}>
              Change tags
            </Button>
          )}
        </>
      }
    >
      {all.isPending ? (
        <Spinner />
      ) : all.isError ? (
        <ErrorState error={all.error} onRetry={() => void all.refetch()} compact />
      ) : all.data.items.length === 0 ? (
        <EmptyState title="No tags yet" compact icon={<TagIcon className="size-8" aria-hidden />}>
          Super administrators add tags under Settings → Patching.
        </EmptyState>
      ) : (
        <ul className="flex flex-col gap-1">
          {all.data.items.map((t) => (
            <li key={t.id} className="flex items-center justify-between gap-3 rounded-md px-2 py-1.5">
              <TagChip tag={t} />
              <select
                aria-label={`What to do with ${t.name}`}
                className="rounded-md border border-line bg-surface px-2 py-1 text-sm"
                value={changes[t.id] ?? ""}
                onChange={(e) => setChanges({ ...changes, [t.id]: e.target.value as Change })}
              >
                <option value="">No change</option>
                <option value="add">Give</option>
                <option value="remove">Take</option>
              </select>
            </li>
          ))}
        </ul>
      )}
      {failed.length > 0 && (
        <Alert tone="danger" title={`${plural(failed.length, "device")} not changed`} className="mt-3">
          <ul className="space-y-0.5">
            {failed.map((f) => (
              <li key={f.id}>
                {names.get(f.id) ?? f.id}: {f.message || "The patching engine did not say why."}
              </li>
            ))}
          </ul>
        </Alert>
      )}
      <InlineError error={save.error} />
    </Dialog>
  );
}
