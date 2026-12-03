import { useState, type FormEvent } from "react";
import { api, ApiError } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { AuditRestoredResult, AuditState } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, InlineError, TextField } from "../../components/ui";

/**
 * Shown on the audit log when the server started without the log's identity row (ADR-0062). It refuses every audit
 * record until a super administrator says what happened: the same thing `easyrmm-server audit restored` does, with the
 * same options.
 */
export function AuditRestrictedBanner() {
  const { isSuperAdmin } = useAuth();
  const state = useApi<AuditState>("/audit/state", undefined, { refetchInterval: (s) => (s?.restricted ? 15_000 : false) });
  const [open, setOpen] = useState(false);
  if (!state.data?.restricted) return null;
  return (
    <Alert tone="danger" title="The audit log is restricted" className="mb-3">
      <p>
        This server found no identity row for its audit log, which happens when the database was restored from a backup. It writes no audit record, so changes that need one are refused, and audit forwarding is on hold, until
        this is settled.
      </p>
      {isSuperAdmin ? (
        <div className="mt-2">
          <Button variant="primary" onClick={() => setOpen(true)}>
            Record the restore
          </Button>
          <RecordRestore open={open} onClose={() => setOpen(false)} />
        </div>
      ) : (
        <p className="mt-2">A super administrator can settle it here.</p>
      )}
    </Alert>
  );
}

function RecordRestore({ open, onClose }: { open: boolean; onClose: () => void }) {
  const toast = useToast();
  const [discarded, setDiscarded] = useState("");
  const [resumesAfter, setResumesAfter] = useState("");
  const [force, setForce] = useState(false);
  const [stopForwarding, setStopForwarding] = useState(false);
  const record = useApiMutation(
    () =>
      api.post<AuditRestoredResult>("/audit/restored", {
        discarded: discarded.trim(),
        resumesAfter: resumesAfter.trim() === "" ? null : Number(resumesAfter),
        force,
        stopForwarding,
      }),
    {
      invalidate: ["/audit", "/settings/audit-forwarding"],
      onSuccess: (r) => {
        toast.success(r.forwardingStopped ? "Recorded. Audit forwarding is off; turn it on again in Settings, Audit forwarding." : "Recorded. The audit log takes records again.");
        onClose();
      },
    },
  );
  const fields = record.error instanceof ApiError ? record.error.fields : {};
  function submit(e: FormEvent) {
    e.preventDefault();
    record.mutate();
  }
  return (
    <Dialog
      open={open}
      onClose={onClose}
      title="Record the restore"
      description="This writes one audit_log.restored record that says where the log resumes, and lets the log take records again. It asks for your second factor."
      footer={
        <>
          <Button variant="ghost" onClick={onClose}>
            Cancel
          </Button>
          <Button variant="primary" type="submit" form="audit-restored" disabled={record.isPending}>
            {record.isPending ? "Recording…" : "Record the restore"}
          </Button>
        </>
      }
    >
      <form id="audit-restored" onSubmit={submit} className="flex flex-col gap-3">
        <TextField
          label="Last record of the server this replaces"
          hint="Optional. Written ID:HASH, or ID:none, as `easyrmm-server audit head` prints it on the old server. Record IDs then continue after it."
          value={discarded}
          onChange={(e) => setDiscarded(e.target.value)}
          error={fields.discarded}
          placeholder="1796000000000000:3f2a…"
          spellCheck={false}
          autoComplete="off"
        />
        <TextField
          label="Resumes after record"
          hint="Optional. The ID of the last record in the restored copy, when records were written after the restore."
          inputMode="numeric"
          value={resumesAfter}
          onChange={(e) => setResumesAfter(e.target.value.replace(/\D/g, ""))}
          error={fields.resumesAfter}
        />
        <label className="flex items-start gap-2 text-sm">
          <input type="checkbox" className="mt-1 size-4 accent-accent" checked={force} onChange={(e) => setForce(e.target.checked)} />
          <span>The ID above is right even though it is more than a day ahead of this server&apos;s clock.</span>
        </label>
        <label className="flex items-start gap-2 text-sm">
          <input type="checkbox" className="mt-1 size-4 accent-accent" checked={stopForwarding} onChange={(e) => setStopForwarding(e.target.checked)} />
          <span>Turn audit forwarding off. Use it when this is a test of a backup, so the production collector gets nothing.</span>
        </label>
        <InlineError error={record.error} fields={["discarded", "resumesAfter"]} />
      </form>
    </Dialog>
  );
}
