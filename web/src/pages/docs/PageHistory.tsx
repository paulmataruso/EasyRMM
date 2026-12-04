// A page's history (ADR-0066, "Pages"): every revision, any one shown, a line diff between two computed here, restore
// as a new revision, and, for Organization Administrators, redaction of a revision that holds a secret.

import { useMemo, useState } from "react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { DocPage, PageRevision } from "../../api/pageTypes";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Badge, Button, EmptyState, ErrorState, InlineError, SelectField, Spinner, TextField } from "../../components/ui";
import { formatDateTime } from "../../lib/format";
import { diffLines } from "../../lib/lineDiff";

const LINE_CLASS = { same: "", added: "bg-ok/10 text-ok", removed: "bg-danger/10 text-danger line-through" } as const;
const MARK = { same: " ", added: "+", removed: "-" } as const;

export function PageHistory({ page, canRedact, onClose }: { page: DocPage; canRedact: boolean; onClose: () => void }) {
  const toast = useToast();
  const list = useApi<{ items: PageRevision[] }>(`/pages/${page.id}/revisions`);
  const [shown, setShown] = useState<number | null>(null);
  const [against, setAgainst] = useState<string>("previous");
  const [redacting, setRedacting] = useState<PageRevision | null>(null);
  const [reason, setReason] = useState("");
  const items = list.data?.items ?? [];
  const top = shown ?? items[0]?.number ?? null;
  const one = useApi<PageRevision>(top ? `/pages/${page.id}/revisions/${top}` : null);
  const otherNumber = against === "previous" ? (items.find((r) => r.number < (top ?? 0))?.number ?? null) : against === "none" ? null : Number(against);
  const other = useApi<PageRevision>(otherNumber ? `/pages/${page.id}/revisions/${otherNumber}` : null);
  const diff = useMemo(() => (one.data && other.data ? diffLines(other.data.body ?? "", one.data.body ?? "") : null), [one.data, other.data]);

  const restore = useApiMutation((n: number) => api.post<DocPage>(`/pages/${page.id}/revisions/${n}/restore`, { baseVersion: page.version }), {
    invalidate: ["/pages", "/search", "/audit"],
    onSuccess: () => {
      toast.success("Restored as a new version.");
      onClose();
    },
  });
  const redact = useApiMutation((r: PageRevision) => api.post(`/pages/${page.id}/revisions/${r.number}/redact`, { reason }), {
    invalidate: [`/pages/${page.id}/revisions`, "/audit"],
    onSuccess: () => {
      toast.success("The revision was redacted.");
      setRedacting(null);
      setReason("");
    },
  });

  return (
    <Dialog open onClose={onClose} size="lg" title={`History of ${page.title}`} description="Every save is a version. Saves by the same person within ten minutes are one version.">
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} compact />
      ) : items.length === 0 ? (
        <EmptyState compact title="No history">
          This page has no saved versions.
        </EmptyState>
      ) : (
        <div className="grid grid-cols-1 gap-4 md:grid-cols-3">
          <ul aria-label="Versions" className="max-h-96 divide-y divide-line overflow-auto rounded border border-line">
            {items.map((r) => (
              <li key={r.id}>
                <button type="button" aria-current={r.number === top} onClick={() => setShown(r.number)} className={`w-full px-3 py-2 text-left text-sm hover:bg-raised ${r.number === top ? "bg-raised" : ""}`}>
                  <span className="font-medium">Version {r.number}</span> {r.current && <Badge tone="ok">Current</Badge>} {r.redacted && <Badge tone="warn">Redacted</Badge>}
                  <span className="block text-xs text-muted">
                    {formatDateTime(r.lastSavedAt)} by {r.authorName || "the system"}
                  </span>
                  {r.note && <span className="block text-xs">{r.note}</span>}
                </button>
              </li>
            ))}
          </ul>
          <div className="md:col-span-2">
            {one.isPending ? (
              <Spinner />
            ) : one.isError ? (
              <ErrorState error={one.error} compact />
            ) : (
              <>
                <div className="mb-2 flex flex-wrap items-end gap-2">
                  <SelectField label="Compare with" value={against} onChange={(e) => setAgainst(e.target.value)}>
                    <option value="previous">The version before</option>
                    <option value="none">Nothing (show the text)</option>
                    {items
                      .filter((r) => r.number !== top && !r.redacted)
                      .map((r) => (
                        <option key={r.id} value={String(r.number)}>
                          Version {r.number}
                        </option>
                      ))}
                  </SelectField>
                  {page.canManage && !one.data.redacted && !one.data.current && (
                    <Button size="sm" loading={restore.isPending} onClick={() => restore.mutate(one.data.number)}>
                      Restore this version
                    </Button>
                  )}
                  {canRedact && !one.data.redacted && !one.data.current && (
                    <Button size="sm" variant="danger" onClick={() => setRedacting(one.data)}>
                      Redact
                    </Button>
                  )}
                </div>
                <InlineError error={restore.error} />
                {one.data.redacted ? (
                  <p className="text-sm text-muted">The text of this version was redacted.</p>
                ) : (
                  <>
                    {one.data.sha256 && <p className="mb-1 break-all font-mono text-xs text-muted">SHA-256 {one.data.sha256}</p>}
                    <pre aria-label="Changes" className="max-h-80 overflow-auto rounded border border-line p-2 font-mono text-xs">
                      {diff
                        ? diff.map((l, i) => (
                            <div key={i} className={LINE_CLASS[l.kind]}>
                              {MARK[l.kind]} {l.text}
                            </div>
                          ))
                        : (one.data.body ?? "")}
                    </pre>
                  </>
                )}
              </>
            )}
          </div>
        </div>
      )}
      <Dialog
        open={redacting !== null}
        onClose={() => setRedacting(null)}
        size="sm"
        title={`Redact version ${redacting?.number ?? ""}`}
        description="Its title and text are emptied for good, for a secret pasted into the page. Backups made before keep the text until they expire."
        footer={
          <>
            <Button onClick={() => setRedacting(null)}>Cancel</Button>
            <Button variant="danger" loading={redact.isPending} disabled={reason.trim() === ""} onClick={() => redacting && redact.mutate(redacting)}>
              Redact
            </Button>
          </>
        }
      >
        <TextField label="Reason" value={reason} onChange={(e) => setReason(e.target.value)} maxLength={200} />
        <InlineError error={redact.error} fields={["reason"]} />
      </Dialog>
    </Dialog>
  );
}
