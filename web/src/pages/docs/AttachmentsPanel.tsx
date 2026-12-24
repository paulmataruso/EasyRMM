// Files kept with a device, an asset, a page, a site or an organization (ADR-0066, slice 3): contracts, diagrams, photos of the rack.
// A file is never opened inside the console's own page: Download saves it, and only pictures show as themselves.

import { useRef, useState } from "react";
import { Download, Eye, File as FileIcon, FileUp, ImageIcon, RotateCcw, Trash2, Upload } from "lucide-react";
import { api, apiUrl } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { Attachment, AttachmentSubject } from "../../api/attachmentTypes";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Badge, Button, Card, EmptyState, ErrorState, IconButton, InlineError, Spinner } from "../../components/ui";
import { formatDateTime, formatSize } from "../../lib/format";

/** The most a file may be: 25 MiB. Checked here only to spare the wait; the server decides. */
export const MAX_FILE_BYTES = 25 * 1024 * 1024;

const ACCEPT = ".pdf,.png,.jpg,.jpeg,.gif,.webp,.docx,.xlsx,.pptx,.vsdx,.odt,.ods,.odp,.txt,.csv,.md,.log,.json,.xml,.yaml,.yml,.conf,.cfg,.ini,.drawio,.svg";

function Thumb({ a }: { a: Attachment }) {
  const [failed, setFailed] = useState(false);
  if (a.hasThumbnail && !failed) {
    return <img src={apiUrl(`/attachments/${a.id}/thumbnail`)} alt="" width={40} height={40} className="size-10 rounded border border-line object-cover" onError={() => setFailed(true)} />;
  }
  return (
    <span className="flex size-10 items-center justify-center rounded border border-line text-muted" aria-hidden>
      <FileIcon className="size-5" />
    </span>
  );
}

/** The list of a subject's files with upload, download, new version and the trash. */
export function AttachmentsPanel({ subject, id, canManage, title = "Files", className }: { subject: AttachmentSubject; id: string; canManage: boolean; title?: string; className?: string }) {
  const toast = useToast();
  const input = useRef<HTMLInputElement>(null);
  const [replacing, setReplacing] = useState<Attachment | null>(null);
  const [trash, setTrash] = useState(false);
  const [deleting, setDeleting] = useState<Attachment | null>(null);
  const [viewing, setViewing] = useState<Attachment | null>(null);
  const [tooBig, setTooBig] = useState<string | null>(null);
  const params = { subject: `${subject}:${id}`, deleted: trash ? "true" : undefined };
  const list = useApi<{ items: Attachment[] }>("/attachments", params);
  const refresh = ["/attachments", `/organizations`];

  const upload = useApiMutation(
    ({ file, replaces }: { file: File; replaces: Attachment | null }) =>
      api.upload<Attachment>("/attachments", file, {
        params: { subject: `${subject}:${id}`, replaces: replaces?.id },
        headers: { "X-File-Name": encodeURIComponent(file.name) },
      }),
    { invalidate: refresh, onSuccess: (a) => toast.success(`${a.name} was added.`) },
  );
  const remove = useApiMutation((a: Attachment) => api.del(`/attachments/${a.id}`), {
    invalidate: refresh,
    onSuccess: () => {
      toast.success("The file is in the trash for 30 days.");
      setDeleting(null);
    },
  });
  const restore = useApiMutation((a: Attachment) => api.post(`/attachments/${a.id}/restore`), {
    invalidate: refresh,
    onSuccess: () => toast.success("The file was restored."),
  });

  const choose = (file: File | undefined) => {
    if (!file) return;
    if (file.size > MAX_FILE_BYTES) {
      setTooBig(`${file.name} is ${formatSize(file.size)}. Files can be at most 25 MiB.`);
      return;
    }
    setTooBig(null);
    upload.mutate({ file, replaces: replacing });
    setReplacing(null);
  };
  const pick = (a: Attachment | null) => {
    setReplacing(a);
    input.current?.click();
  };
  const items = list.data?.items ?? [];

  return (
    <Card
      title={title}
      className={className}
      actions={
        <div className="flex flex-wrap gap-2">
          <Button size="sm" variant={trash ? "primary" : "secondary"} aria-pressed={trash} icon={<Trash2 className="size-3.5" aria-hidden />} onClick={() => setTrash((t) => !t)}>
            Trash
          </Button>
          {canManage && !trash && (
            <Button size="sm" variant="primary" icon={<Upload className="size-3.5" aria-hidden />} loading={upload.isPending} onClick={() => pick(null)}>
              Upload a file
            </Button>
          )}
        </div>
      }
    >
      <input
        ref={input}
        type="file"
        accept={ACCEPT}
        className="sr-only"
        aria-label="Choose a file to upload"
        tabIndex={-1}
        onChange={(e) => {
          choose(e.target.files?.[0]);
          e.target.value = "";
        }}
      />
      {tooBig && <p role="alert" className="mb-3 text-sm text-danger">{tooBig}</p>}
      <InlineError error={upload.error ?? restore.error} />
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} compact />
      ) : items.length === 0 ? (
        <EmptyState compact icon={<FileUp className="size-5" aria-hidden />} title={trash ? "The trash is empty" : "No files yet"}>
          {trash ? "Deleted files stay here for 30 days." : "Contracts, diagrams and photos kept with this record go here. Files can be at most 25 MiB."}
        </EmptyState>
      ) : (
        <ul className="divide-y divide-line" aria-label={trash ? "Files in the trash" : "Files"}>
          {items.map((a) => (
            <li key={a.id} className="flex flex-wrap items-center gap-3 py-2">
              <Thumb a={a} />
              <div className="min-w-0 flex-1">
                <p className="break-all font-medium">
                  {a.name} {a.superseded && <Badge tone="neutral">Older version</Badge>}
                </p>
                <p className="text-xs text-muted">
                  {formatSize(a.size)} · added {formatDateTime(a.uploadedAt)}
                  {a.uploadedBy ? ` by ${a.uploadedBy}` : ""}
                </p>
              </div>
              <div className="flex items-center gap-1">
                {trash ? (
                  a.canManage && (
                    <Button size="sm" icon={<RotateCcw className="size-3.5" aria-hidden />} loading={restore.isPending && restore.variables?.id === a.id} onClick={() => restore.mutate(a)}>
                      Restore
                    </Button>
                  )
                ) : (
                  <>
                    {a.previewable && (
                      <IconButton label={`View ${a.name}`} onClick={() => setViewing(a)}>
                        <Eye className="size-4" aria-hidden />
                      </IconButton>
                    )}
                    {subject === "page" && a.previewable && (
                      <IconButton
                        label={`Copy the code that shows ${a.name} in the page`}
                        onClick={() => {
                          // A page shows its own pictures by an attachment: reference (ADR-0066, "Pages").
                          void navigator.clipboard?.writeText(`![${a.name.replace(/[[\]]/g, "")}](attachment:${a.id})`).then(() => toast.success("Copied. Paste it where the picture should show."));
                        }}
                      >
                        <ImageIcon className="size-4" aria-hidden />
                      </IconButton>
                    )}
                    <a href={apiUrl(`/attachments/${a.id}/content`)} download className="inline-flex" aria-label={`Download ${a.name}`}>
                      <span className="inline-flex size-8 items-center justify-center rounded text-muted hover:bg-surface-2 hover:text-fg">
                        <Download className="size-4" aria-hidden />
                      </span>
                    </a>
                    {a.canManage && (
                      <>
                        <IconButton label={`Upload a new version of ${a.name}`} onClick={() => pick(a)}>
                          <FileUp className="size-4" aria-hidden />
                        </IconButton>
                        <IconButton label={`Delete ${a.name}`} onClick={() => setDeleting(a)}>
                          <Trash2 className="size-4" aria-hidden />
                        </IconButton>
                      </>
                    )}
                  </>
                )}
              </div>
            </li>
          ))}
        </ul>
      )}
      <Dialog open={viewing !== null} onClose={() => setViewing(null)} title={viewing?.name ?? ""} size="lg">
        {viewing && <img src={apiUrl(`/attachments/${viewing.id}/preview`)} alt={viewing.name} className="mx-auto max-h-[70vh] max-w-full" />}
      </Dialog>
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => {
          setDeleting(null);
          remove.reset();
        }}
        onConfirm={() => deleting && remove.mutate(deleting)}
        title="Delete file"
        confirmLabel="Delete file"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        <p>Move {deleting?.name} to the trash? It stays there for 30 days and can be restored until then.</p>
      </ConfirmDialog>
    </Card>
  );
}
