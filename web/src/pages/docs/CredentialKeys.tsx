// The organization's credential key and the keystore's encrypted export and import (ADR-0066, slice 7). All three ask
// for your second factor and are recorded. The export is the only way a customer's credentials leave as a file: each is
// sealed in the keystore under a key made from a passphrase you choose, and the file holds no name, user name or
// secret in the clear. The import opens it in the keystore too, and a check proves the file and the passphrase open
// before anything is written.

import { useRef, useState, type FormEvent } from "react";
import { Download, RefreshCw, Upload } from "lucide-react";
import { ApiError, api } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, InlineError, TextField } from "../../components/ui";
import { useApi } from "../../api/hooks";
import { formatDateTime } from "../../lib/format";

const MIN_PASSPHRASE = 12;

/** Hands text to the browser as a file to save. */
function saveFile(name: string, text: string): void {
  const url = URL.createObjectURL(new Blob([text], { type: "application/octet-stream" }));
  const a = document.createElement("a");
  a.href = url;
  a.download = name;
  document.body.append(a);
  a.click();
  a.remove();
  // Not at once: a browser that has not started the download yet would lose the file.
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

function fieldError(error: unknown, field: string): string | undefined {
  return error instanceof ApiError ? error.fields[field] : undefined;
}

interface ImportResult {
  valid: boolean;
  total: number;
  created: number;
  existing: number;
  checkOnly: boolean;
}

interface ExportRequest {
  id: string;
  requester: string;
  reason: string;
  state: "pending" | "approved" | "denied" | "used" | "expired";
  approver?: string;
  createdAt: string;
  mine: boolean;
  canDecide: boolean;
  usable: boolean;
}

export function CredentialKeys({ organizationId }: { organizationId: string }) {
  const [dialog, setDialog] = useState<"export" | "import" | "rotate" | "ask" | null>(null);
  const [spending, setSpending] = useState<string | null>(null);
  const toast = useToast();
  const base = `/organizations/${organizationId}/credentials`;
  const requests = useApi<{ needsApproval: boolean; items: ExportRequest[] }>(`${base}/export-requests`);
  const needsApproval = requests.data?.needsApproval === true;
  const decide = useApiMutation(({ id, approve }: { id: string; approve: boolean }) => api.post(`/credential-export-requests/${id}/${approve ? "approve" : "deny"}`), {
    invalidate: [`${base}/export-requests`, "/audit"],
    onSuccess: () => toast.success("Your decision was recorded."),
  });
  const rotate = useApiMutation(() => api.post(`${base}/rotate-key`), {
    invalidate: ["/credentials", "/audit"],
    onSuccess: () => {
      setDialog(null);
      toast.success("A new key was made. The credentials are moving to it.");
    },
  });
  return (
    <Card title="Key and export">
      <div className="flex max-w-2xl flex-col gap-3 text-sm">
        <p className="text-muted">
          Every credential of this organization is sealed to one key held in the keystore. Rotate it to move them to a new key, or export them as an
          encrypted file when the customer leaves. Each asks for your second factor.
        </p>
        <div className="flex flex-wrap gap-2">
          <Button variant="secondary" icon={<RefreshCw className="size-3.5" aria-hidden />} onClick={() => setDialog("rotate")}>
            Rotate the key
          </Button>
          <Button variant="secondary" icon={<Download className="size-3.5" aria-hidden />} onClick={() => setDialog(needsApproval ? "ask" : "export")}>
            {needsApproval ? "Ask to export credentials" : "Export credentials"}
          </Button>
          <Button variant="secondary" icon={<Upload className="size-3.5" aria-hidden />} onClick={() => setDialog("import")}>
            Import credentials
          </Button>
        </div>
        {needsApproval && (
          <div>
            <p className="mb-1 text-muted">Exports of this organization&apos;s credentials need a second person&apos;s approval. An approval is good for an hour and one export.</p>
            <InlineError error={decide.error} />
            <ul aria-label="Export requests" className="flex flex-col gap-1">
              {(requests.data?.items ?? []).slice(0, 5).map((r) => (
                <li key={r.id} className="flex flex-wrap items-center gap-2 rounded border border-line px-2 py-1">
                  <span>
                    {r.requester}: {r.reason}
                  </span>
                  <Badge tone={r.state === "approved" ? "ok" : r.state === "pending" ? "warn" : "neutral"}>{r.state}</Badge>
                  <span className="text-xs text-muted">{formatDateTime(r.createdAt)}</span>
                  {r.canDecide && (
                    <>
                      <Button size="sm" variant="primary" loading={decide.isPending} onClick={() => decide.mutate({ id: r.id, approve: true })}>
                        Approve
                      </Button>
                      <Button size="sm" loading={decide.isPending} onClick={() => decide.mutate({ id: r.id, approve: false })}>
                        Deny
                      </Button>
                    </>
                  )}
                  {r.usable && (
                    <Button
                      size="sm"
                      variant="primary"
                      onClick={() => {
                        setSpending(r.id);
                        setDialog("export");
                      }}
                    >
                      Export now
                    </Button>
                  )}
                </li>
              ))}
            </ul>
          </div>
        )}
      </div>
      <ConfirmDialog
        open={dialog === "rotate"}
        onClose={() => setDialog(null)}
        onConfirm={() => rotate.mutate()}
        title="Rotate the credential key?"
        confirmLabel="Rotate"
        loading={rotate.isPending}
        error={rotate.error}
      >
        A new key is made and the keystore moves every credential to it inside itself. No secret is shown to anyone. The old key is kept, wrapped, until every
        credential has moved.
      </ConfirmDialog>
      {dialog === "ask" && <AskDialog base={base} onClose={() => setDialog(null)} />}
      {dialog === "export" && (
        <ExportDialog
          base={base}
          requestId={spending}
          onClose={() => {
            setDialog(null);
            setSpending(null);
            void requests.refetch();
          }}
        />
      )}
      {dialog === "import" && <ImportDialog base={base} onClose={() => setDialog(null)} />}
    </Card>
  );
}

function AskDialog({ base, onClose }: { base: string; onClose: () => void }) {
  const toast = useToast();
  const [reason, setReason] = useState("");
  const ask = useApiMutation((r: string) => api.post(`${base}/export-requests`, { reason: r }), {
    invalidate: [`${base}/export-requests`, "/audit"],
    onSuccess: () => {
      toast.success("Another administrator was asked to approve it.");
      onClose();
    },
  });
  return (
    <Dialog open onClose={onClose} size="sm" title="Ask to export the credentials" description="A second person approves it first. Your second factor is asked for, and the request is recorded.">
      <form
        onSubmit={(e: FormEvent) => {
          e.preventDefault();
          ask.mutate(reason);
        }}
        className="flex flex-col gap-3"
      >
        <TextField label="Why do you need it?" value={reason} onChange={(e) => setReason(e.target.value)} maxLength={200} required autoFocus />
        <InlineError error={ask.error} fields={["reason"]} />
        <div className="flex gap-2">
          <Button type="submit" variant="primary" loading={ask.isPending} disabled={reason.trim() === ""}>
            Ask
          </Button>
          <Button type="button" onClick={onClose}>
            Cancel
          </Button>
        </div>
      </form>
    </Dialog>
  );
}

function ExportDialog({ base, requestId, onClose }: { base: string; requestId: string | null; onClose: () => void }) {
  const toast = useToast();
  const [pass, setPass] = useState("");
  const [again, setAgain] = useState("");
  const [error, setError] = useState<unknown>(null);
  const [pending, setPending] = useState(false);
  const ok = pass.length >= MIN_PASSPHRASE && pass === again;
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (!ok) return;
    setPending(true);
    setError(null);
    try {
      const file = await api.post<string>(`${base}/export`, requestId ? { passphrase: pass, requestId } : { passphrase: pass });
      saveFile(`credentials-${new Date().toISOString().slice(0, 10)}.easyrmm-credentials`, file);
      toast.success("The encrypted file was saved. Keep the passphrase apart from it: without it nothing can be read.");
      onClose();
    } catch (err) {
      setError(err);
    } finally {
      setPending(false);
    }
  };
  return (
    <Dialog
      open
      onClose={onClose}
      size="sm"
      title="Export the credentials"
      description="Each credential is sealed in the keystore under a key made from your passphrase. The export is recorded."
    >
      <form onSubmit={(e) => void submit(e)} className="flex flex-col gap-3">
        <TextField label="Passphrase" type="password" autoComplete="new-password" hint="At least 12 characters. Store it apart from the file." value={pass} onChange={(e) => setPass(e.target.value)} error={fieldError(error, "passphrase")} required autoFocus />
        <TextField label="Passphrase again" type="password" autoComplete="new-password" value={again} onChange={(e) => setAgain(e.target.value)} required />
        {again !== "" && pass !== again && <p className="text-xs text-danger">The two passphrases differ.</p>}
        <InlineError error={error} fields={["passphrase"]} />
        <div className="flex gap-2">
          <Button type="submit" variant="primary" loading={pending} disabled={!ok}>
            Export
          </Button>
          <Button type="button" onClick={onClose}>
            Cancel
          </Button>
        </div>
      </form>
    </Dialog>
  );
}

function ImportDialog({ base, onClose }: { base: string; onClose: () => void }) {
  const toast = useToast();
  const input = useRef<HTMLInputElement>(null);
  const [text, setText] = useState<string | null>(null);
  const [name, setName] = useState("");
  const [pass, setPass] = useState("");
  const [error, setError] = useState<unknown>(null);
  const [checked, setChecked] = useState<ImportResult | null>(null);
  const [pending, setPending] = useState(false);
  const run = async (checkOnly: boolean) => {
    if (text === null) return;
    setPending(true);
    setError(null);
    try {
      const res = await api.post<ImportResult>(`${base}/import`, { passphrase: pass, checkOnly, file: JSON.parse(text) as unknown });
      if (checkOnly) {
        setChecked(res);
      } else {
        toast.success(`${res.created} credential${res.created === 1 ? "" : "s"} restored.`);
        onClose();
      }
    } catch (err) {
      setError(err);
    } finally {
      setPending(false);
    }
  };
  const pick = async (f: File | undefined) => {
    setChecked(null);
    setError(null);
    if (!f) return;
    if (f.size > 24 << 20) {
      setError(new Error("The file is too large."));
      return;
    }
    try {
      const t = await f.text();
      JSON.parse(t);
      setText(t);
      setName(f.name);
    } catch {
      setText(null);
      setName("");
      setError(new Error("This is not a credential export."));
    }
  };
  return (
    <Dialog open onClose={onClose} size="sm" title="Import credentials" description="Choose a file made by Export and type its passphrase. Check first: nothing is written until you restore.">
      <form
        onSubmit={(e: FormEvent) => {
          e.preventDefault();
          void run(true);
        }}
        className="flex flex-col gap-3"
      >
        <div>
          <input ref={input} type="file" accept=".easyrmm-credentials,application/octet-stream,application/json" className="sr-only" aria-label="Credential export file" onChange={(e) => void pick(e.target.files?.[0])} />
          <Button type="button" onClick={() => input.current?.click()}>
            Choose the file
          </Button>
          <span className="ml-2 text-sm text-muted">{name || "No file chosen"}</span>
        </div>
        <TextField
          label="Passphrase"
          type="password"
          autoComplete="off"
          value={pass}
          onChange={(e) => {
            setPass(e.target.value);
            setChecked(null);
          }}
          error={fieldError(error, "passphrase")}
          required
        />
        <InlineError error={error} fields={["passphrase", "file"]} />
        {checked && (
          <Alert tone="ok">
            The file opens. It holds {checked.total} credential{checked.total === 1 ? "" : "s"}: {checked.created} to restore, {checked.existing} already here (left as they are).
          </Alert>
        )}
        <div className="flex gap-2">
          <Button type="submit" loading={pending && !checked} disabled={text === null || pass.length < MIN_PASSPHRASE}>
            Check the file
          </Button>
          <Button type="button" variant="primary" loading={pending && !!checked} disabled={!checked || checked.created === 0} onClick={() => void run(false)}>
            Restore
          </Button>
          <Button type="button" onClick={onClose}>
            Cancel
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
