import { useState } from "react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { ComplianceSettings, RetentionPreview } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, Card, Field, InlineError, Input } from "../../components/ui";
import { formatDateTime } from "../../lib/format";

/**
 * How long compliance records are kept, and the purge of the ones past it (ADR-0078, section 11). The period is 6 years
 * unless set here. Nothing is removed by itself: a person who may approve removes the old records on purpose, after seeing
 * how many there are, and the removal is written to the audit log. The latest result of each control and every assessment,
 * attestation and audit entry stay.
 */
export function RetentionSetting({ organizationId, settings }: { organizationId: string; settings: ComplianceSettings }) {
  const toast = useToast();
  const { canAt } = useAuth();
  const canPurge = canAt("compliance.approve", { organizationId });
  const [years, setYears] = useState<string | null>(null);
  const [confirm, setConfirm] = useState(false);
  const value = years ?? String(settings.retentionYears);
  const n = Number(value);
  const valid = Number.isInteger(n) && n >= 1 && n <= 50;

  const preview = useApi<RetentionPreview>(canPurge ? `/organizations/${organizationId}/compliance/retention` : null);
  const save = useApiMutation(() => api.put<ComplianceSettings>(`/organizations/${organizationId}/compliance/settings`, { ...settings, retentionYears: n }), {
    invalidate: [`/organizations/${organizationId}/compliance`],
    onSuccess: () => {
      setYears(null);
      toast.success("Saved.");
    },
  });
  const purge = useApiMutation(() => api.post<RetentionPreview>(`/organizations/${organizationId}/compliance/retention/purge`), {
    invalidate: [`/organizations/${organizationId}/compliance`],
    onSuccess: (r) => {
      setConfirm(false);
      toast.success(`Removed ${r.results.toLocaleString()} old results and ${r.evidence.toLocaleString()} evidence items.`);
    },
  });

  const p = preview.data;
  const nothing = p !== undefined && p.results === 0 && p.evidence === 0;
  return (
    <Card title="Keeping records">
      <div className="flex flex-wrap items-end gap-3">
        <Field label="Keep records for (years)" htmlFor="retention-years" hint="1 to 50. The default is 6.">
          <Input id="retention-years" type="number" min={1} max={50} className="w-28" value={value} onChange={(e) => setYears(e.target.value)} />
        </Field>
        <Button disabled={years === null || !valid} loading={save.isPending} onClick={() => save.mutate(undefined)}>
          Save
        </Button>
      </div>
      <InlineError error={save.error} />
      {canPurge && p && (
        <div className="mt-4 border-t border-line pt-3">
          <p className="text-sm">
            {nothing
              ? `Nothing is older than ${p.years} years (before ${formatDateTime(p.cutoff)}), so there is nothing to remove.`
              : `Older than ${p.years} years (before ${formatDateTime(p.cutoff)}): ${p.results.toLocaleString()} old results and ${p.evidence.toLocaleString()} superseded or expired evidence items.`}
          </p>
          <p className="mt-1 text-xs text-muted">
            The latest result of every control stays, and so does every assessment, attestation and audit entry. Evidence that a recent assessment uses stays.
          </p>
          <div className="mt-3">
            <Button variant="danger" disabled={nothing} onClick={() => setConfirm(true)}>
              Remove old records
            </Button>
          </div>
        </div>
      )}
      <ConfirmDialog
        open={confirm}
        onClose={() => setConfirm(false)}
        onConfirm={() => purge.mutate(undefined)}
        title="Remove old records"
        confirmLabel="Remove"
        tone="danger"
        loading={purge.isPending}
        error={purge.error}
      >
        This permanently removes {p?.results.toLocaleString() ?? "the"} old results and {p?.evidence.toLocaleString() ?? "the"} evidence items older than {p?.years ?? settings.retentionYears} years. It cannot be undone. It is written to the audit log.
      </ConfirmDialog>
    </Card>
  );
}
