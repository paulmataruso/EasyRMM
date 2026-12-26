// Documentation pages at an organization, a site or a device (ADR-0066, "Pages"): the list, one page shown or edited,
// its files, its history, the trash and, for Organization Administrators, the organization's export and the
// redaction of history. A restricted page is shown only to those who may read it; the others do not see that it exists.

import { useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { Download, FilePlus2, History, Lock, Pencil, Pin, RotateCcw, Trash2 } from "lucide-react";
import { api, apiUrl } from "../../api/client";
import { pathKey, useApi, useApiMutation } from "../../api/hooks";
import type { DocPage, PageSubject } from "../../api/pageTypes";
import type { Site } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Badge, Button, Card, EmptyState, ErrorState, InlineError, SelectField, Spinner, TextField } from "../../components/ui";
import { formatDateTime } from "../../lib/format";
import { AttachmentsPanel } from "./AttachmentsPanel";
import { PageAssetLinks } from "./PageAssetLinks";
import { Markdown } from "./Markdown";
import { PageEditor } from "./PageEditor";
import { PageHistory } from "./PageHistory";
import { useUrlState } from "../../lib/urlState";
import { FROM_PARENT, useLeaveForm } from "../../lib/leaveForm";

type Mode = { kind: "list" } | { kind: "view"; id: string } | { kind: "edit"; id: string | null };

export function PagesPanel({
  subject,
  id,
  organizationId,
  canManage,
  canAdminister = false,
  title = "Pages",
}: {
  subject: PageSubject;
  id: string;
  organizationId: string;
  canManage: boolean;
  /** org.manage at the organization: the export, the emptied trash and the redaction of history. */
  canAdminister?: boolean;
  title?: string;
}) {
  const toast = useToast();
  // Which page is open, and whether it is being edited, is in the URL: ?page=<id>, ?page=new, ?page=<id>&edit=1.
  const url = useUrlState();
  const leaveForm = useLeaveForm();
  const open = url.get("page");
  const mode: Mode = open === "new" ? { kind: "edit", id: null } : !open ? { kind: "list" } : url.get("edit") ? { kind: "edit", id: open } : { kind: "view", id: open };
  const [trash, setTrash] = useState(false);
  const [deleting, setDeleting] = useState<DocPage | null>(null);
  const [emptying, setEmptying] = useState(false);
  const [redacting, setRedacting] = useState(false);
  const list = useApi<{ items: DocPage[] }>("/pages", { subject: `${subject}:${id}`, deleted: trash ? "true" : undefined });
  const refresh = ["/pages", "/search", "/audit", `/organizations/${organizationId}/documentation`];

  const restore = useApiMutation((p: DocPage) => api.post(`/pages/${p.id}/restore`), { invalidate: refresh, onSuccess: () => toast.success("The page was restored.") });
  const remove = useApiMutation((p: DocPage) => api.del(`/pages/${p.id}`), {
    invalidate: refresh,
    onSuccess: () => {
      toast.success("The page is in the trash for 30 days.");
      setDeleting(null);
      url.set({ page: null });
    },
  });

  if (mode.kind === "edit") {
    return <EditPage pageId={mode.id} subject={subject} subjectId={id} title={title} refresh={refresh} onDone={(p) => leaveForm({ page: p?.id ?? null, edit: null }, mode.id !== null || !p)} />;
  }
  if (mode.kind === "view") {
    return (
      <ViewPage
        pageId={mode.id}
        canAdminister={canAdminister}
        onBack={() => url.go({ page: null })}
        onEdit={() => url.go({ edit: "1" }, FROM_PARENT)}
        onDelete={setDeleting}
        deleting={deleting}
        remove={remove}
        refresh={refresh}
      />
    );
  }
  const items = list.data?.items ?? [];
  const sections = [...new Set(items.map((p) => p.section))];
  return (
    <Card
      title={title}
      actions={
        <div className="flex flex-wrap gap-2">
          {subject === "organization" && canAdminister && (
            <>
              <a href={apiUrl(`/organizations/${organizationId}/documentation/export`)} download className="inline-flex" aria-label="Export the documentation">
                <span className="inline-flex h-8 items-center gap-1.5 rounded-md border border-line bg-raised px-3 text-sm font-medium hover:bg-hover">
                  <Download className="size-3.5" aria-hidden /> Export
                </span>
              </a>
              <Button size="sm" onClick={() => setRedacting(true)}>
                Redact history
              </Button>
            </>
          )}
          <Button size="sm" variant={trash ? "primary" : "secondary"} aria-pressed={trash} icon={<Trash2 className="size-3.5" aria-hidden />} onClick={() => setTrash((t) => !t)}>
            Trash
          </Button>
          {canManage && !trash && (
            <Button size="sm" variant="primary" icon={<FilePlus2 className="size-3.5" aria-hidden />} onClick={() => url.go({ page: "new" }, FROM_PARENT)}>
              New page
            </Button>
          )}
        </div>
      }
    >
      <InlineError error={restore.error} />
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} compact />
      ) : items.length === 0 ? (
        <EmptyState compact title={trash ? "The trash is empty" : "No pages yet"}>
          {trash ? "Deleted pages stay here for 30 days." : "Write down how this customer's systems are set up, what was agreed, and what to do when something breaks."}
        </EmptyState>
      ) : (
        <div className="flex flex-col gap-4">
          {sections.map((s) => (
            <section key={s || "none"} aria-label={s || "Pages"}>
              {s && <h3 className="mb-1 text-xs font-medium uppercase tracking-wide text-muted">{s}</h3>}
              <ul className="divide-y divide-line rounded border border-line" aria-label={trash ? "Pages in the trash" : s ? `Pages in ${s}` : "Pages"}>
                {items
                  .filter((p) => p.section === s)
                  .map((p) => (
                    <li key={p.id} className="flex flex-wrap items-center gap-2 px-3 py-2">
                      <button type="button" className="min-w-0 flex-1 text-left font-medium hover:underline" onClick={() => url.go({ page: p.id })}>
                        {p.pinned && <Pin className="mr-1 inline size-3.5 text-muted" aria-label="Pinned" />}
                        {p.title}
                        {p.restricted && (
                          <Badge tone="warn" className="ml-2" icon={<Lock className="size-3" aria-hidden />}>
                            Restricted
                          </Badge>
                        )}
                      </button>
                      <span className="text-xs text-muted">
                        {formatDateTime(p.updatedAt)}
                        {p.updatedBy ? ` by ${p.updatedBy}` : ""}
                      </span>
                      {trash && p.canManage && (
                        <Button size="sm" icon={<RotateCcw className="size-3.5" aria-hidden />} loading={restore.isPending && restore.variables?.id === p.id} onClick={() => restore.mutate(p)}>
                          Restore
                        </Button>
                      )}
                    </li>
                  ))}
              </ul>
            </section>
          ))}
        </div>
      )}
      {trash && canAdminister && subject === "organization" && items.length > 0 && (
        <div className="mt-3">
          <Button variant="danger" size="sm" onClick={() => setEmptying(true)}>
            Empty the trash now
          </Button>
        </div>
      )}
      {emptying && <EmptyTrash organizationId={organizationId} refresh={refresh} onClose={() => setEmptying(false)} />}
      {redacting && <RedactHistoryDialog organizationId={organizationId} pages={items} onClose={() => setRedacting(false)} />}
    </Card>
  );
}

function EmptyTrash({ organizationId, refresh, onClose }: { organizationId: string; refresh: string[]; onClose: () => void }) {
  const toast = useToast();
  const empty = useApiMutation(() => api.del<{ deleted: number }>(`/organizations/${organizationId}/pages/trash`), {
    invalidate: refresh,
    onSuccess: (r) => {
      toast.success(`${r.deleted} page${r.deleted === 1 ? "" : "s"} deleted for good.`);
      onClose();
    },
  });
  return (
    <ConfirmDialog open onClose={onClose} onConfirm={() => empty.mutate()} title="Empty the trash" confirmLabel="Delete for good" tone="danger" loading={empty.isPending} error={empty.error}>
      <p>Every page in this organization's trash is deleted now, with its history. This frees their space and cannot be undone.</p>
    </ConfirmDialog>
  );
}

/** Redacts every earlier version of chosen pages, or of every page, for a request to erase what is kept about someone. */
function RedactHistoryDialog({ organizationId, pages, onClose }: { organizationId: string; pages: DocPage[]; onClose: () => void }) {
  const toast = useToast();
  const [reason, setReason] = useState("");
  const [all, setAll] = useState(false);
  const [chosen, setChosen] = useState<string[]>([]);
  const run = useApiMutation(() => api.post<{ redacted: number }>(`/organizations/${organizationId}/pages/redact-history`, { reason, all, pages: all ? [] : chosen }), {
    invalidate: ["/pages", "/audit"],
    onSuccess: (r) => {
      toast.success(`${r.redacted} earlier version${r.redacted === 1 ? "" : "s"} redacted.`);
      onClose();
    },
  });
  return (
    <Dialog
      open
      onClose={onClose}
      title="Redact the history of pages"
      description="Edit the current text of each page first. Every earlier version of the pages you choose is emptied for good. Backups made before keep the text until they expire."
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="danger" loading={run.isPending} disabled={reason.trim() === "" || (!all && chosen.length === 0)} onClick={() => run.mutate()}>
            Redact
          </Button>
        </>
      }
    >
      <label className="mb-2 flex items-center gap-2 text-sm">
        <input type="checkbox" checked={all} onChange={(e) => setAll(e.target.checked)} /> Every page of the organization
      </label>
      {!all && (
        <ul aria-label="Pages" className="mb-3 max-h-48 overflow-auto rounded border border-line p-2">
          {pages.map((p) => (
            <li key={p.id}>
              <label className="flex items-center gap-2 text-sm">
                <input type="checkbox" checked={chosen.includes(p.id)} onChange={(e) => setChosen((c) => (e.target.checked ? [...c, p.id] : c.filter((x) => x !== p.id)))} /> {p.title}
              </label>
            </li>
          ))}
        </ul>
      )}
      <TextField label="Reason" value={reason} onChange={(e) => setReason(e.target.value)} maxLength={200} />
      <InlineError error={run.error} fields={["reason", "pages"]} />
    </Dialog>
  );
}

function EditPage({ pageId, subject, subjectId, title, refresh, onDone }: { pageId: string | null; subject: PageSubject; subjectId: string; title: string; refresh: string[]; onDone: (p: DocPage | null) => void }) {
  const page = useApi<DocPage>(pageId ? `/pages/${pageId}` : null, undefined, { staleTime: 0, refetchOnWindowFocus: false });
  const toast = useToast();
  const client = useQueryClient();
  if (pageId && page.isPending) return <Spinner />;
  if (pageId && page.isError) return <ErrorState error={page.error} onRetry={() => void page.refetch()} />;
  return (
    <Card title={pageId ? `Edit ${page.data?.title ?? ""}` : `New page · ${title}`}>
      <PageEditor
        page={pageId ? (page.data ?? null) : null}
        subject={subject}
        subjectId={subjectId}
        onClose={() => onDone(page.data ?? null)}
        onSaved={(p) => {
          toast.success("Saved.");
          for (const prefix of refresh) void client.invalidateQueries({ queryKey: pathKey(prefix) });
          onDone(p);
        }}
      />
    </Card>
  );
}

function ViewPage({
  pageId,
  canAdminister,
  onBack,
  onEdit,
  onDelete,
  deleting,
  remove,
  refresh,
}: {
  pageId: string;
  canAdminister: boolean;
  onBack: () => void;
  onEdit: () => void;
  onDelete: (p: DocPage | null) => void;
  deleting: DocPage | null;
  remove: { mutate: (p: DocPage) => void; isPending: boolean; error: Error | null; reset: () => void };
  refresh: string[];
}) {
  // A page is read once for each time it is opened: a restricted page's read is recorded.
  const page = useApi<DocPage>(`/pages/${pageId}`, undefined, { refetchOnWindowFocus: false, staleTime: 60_000 });
  const [history, setHistory] = useState(false);
  const [moving, setMoving] = useState(false);
  if (page.isPending) return <Spinner />;
  if (page.isError) return <ErrorState error={page.error} onRetry={() => void page.refetch()} />;
  const p = page.data;
  return (
    <div className="flex flex-col gap-4">
      <Card
        title={p.title}
        actions={
          <div className="flex flex-wrap gap-2">
            <Button size="sm" onClick={onBack}>
              All pages
            </Button>
            <Button size="sm" icon={<History className="size-3.5" aria-hidden />} onClick={() => setHistory(true)}>
              History
            </Button>
            {p.canManage && !p.deletedAt && (
              <>
                <Button size="sm" icon={<Pencil className="size-3.5" aria-hidden />} onClick={onEdit}>
                  Edit
                </Button>
                {!p.deviceId && (
                  <Button size="sm" onClick={() => setMoving(true)}>
                    Move
                  </Button>
                )}
                <Button size="sm" variant="danger" icon={<Trash2 className="size-3.5" aria-hidden />} onClick={() => onDelete(p)}>
                  Delete
                </Button>
              </>
            )}
          </div>
        }
      >
        <p className="mb-3 text-xs text-muted">
          {p.section && `${p.section} · `}
          Version {p.version} · saved {formatDateTime(p.updatedAt)}
          {p.updatedBy ? ` by ${p.updatedBy}` : ""}{" "}
          {p.restricted && (
            <Badge tone="warn" icon={<Lock className="size-3" aria-hidden />}>
              Restricted
            </Badge>
          )}
          {p.deletedAt && <Badge tone="danger">In the trash</Badge>}
        </p>
        {p.format === "markdown" ? <Markdown source={p.body ?? ""} /> : <pre className="whitespace-pre-wrap break-words text-sm">{p.body}</pre>}
      </Card>
      {!p.deletedAt && !p.deviceId && <PageAssetLinks pageId={p.id} organizationId={p.organizationId} canManage={p.canManage} />}
      {!p.deletedAt && <AttachmentsPanel subject="page" id={p.id} canManage={p.canManage} title="Files on this page" />}
      {history && <PageHistory page={p} canRedact={canAdminister} onClose={() => setHistory(false)} />}
      {moving && <MoveDialog page={p} refresh={[...refresh, `/pages/${p.id}`]} onClose={() => setMoving(false)} />}
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => {
          onDelete(null);
          remove.reset();
        }}
        onConfirm={() => deleting && remove.mutate(deleting)}
        title="Delete page"
        confirmLabel="Delete page"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        <p>Move {deleting?.title} to the trash? It stays there for 30 days and can be restored until then.</p>
      </ConfirmDialog>
    </div>
  );
}

function MoveDialog({ page, refresh, onClose }: { page: DocPage; refresh: string[]; onClose: () => void }) {
  const toast = useToast();
  const sites = useApi<{ items: Site[] }>(`/organizations/${page.organizationId}/sites`);
  const [target, setTarget] = useState(page.siteId ?? "");
  const move = useApiMutation(() => api.post<DocPage>(`/pages/${page.id}/move`, { siteId: target === "" ? null : target }), {
    invalidate: refresh,
    onSuccess: () => {
      toast.success("The page was moved.");
      onClose();
    },
  });
  return (
    <Dialog
      open
      onClose={onClose}
      size="sm"
      title="Move page"
      description="A page moves between its organization and its sites, never to another organization."
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" loading={move.isPending} disabled={target === (page.siteId ?? "")} onClick={() => move.mutate()}>
            Move
          </Button>
        </>
      }
    >
      <SelectField label="Move to" value={target} onChange={(e) => setTarget(e.target.value)}>
        <option value="">The organization</option>
        {(sites.data?.items ?? []).map((s) => (
          <option key={s.id} value={s.id}>
            {s.name}
          </option>
        ))}
      </SelectField>
      <InlineError error={move.error} fields={["siteId"]} />
    </Dialog>
  );
}
