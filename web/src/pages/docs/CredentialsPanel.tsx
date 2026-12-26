// Stored credentials at an organization or a site (ADR-0066, slice 7). The record is documentation; the secret is
// sealed in the keystore and is never in a list or any other answer. Revealing or copying one needs a second factor
// (asked for by the console's step-up dialog), a stated reason, and is recorded each time. A revealed secret is held in
// this component's state only, is hidden after 30 seconds, and is dropped when the dialog closes, the tab is hidden or
// the page is left. Copy writes it to the clipboard and never renders it.

import { useState, type FormEvent } from "react";
import { Copy, Eye, KeyRound, Pencil, Plus, Trash2, X } from "lucide-react";
import { api, request } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { Asset } from "../../api/assetTypes";
import type { Credential, CredentialInput, CredentialKind, CredentialLink, DocPage } from "../../api/pageTypes";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { KeystoreNotice } from "../../components/keystore/KeystoreNotice";
import { RevealSecretDialog } from "../../components/keystore/RevealSecretDialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, EmptyState, ErrorState, IconButton, InlineError, SelectField, Spinner, TableWrap, TextareaField, TextField } from "../../components/ui";
import { formatDateTime } from "../../lib/format";

const KIND_LABELS: Record<CredentialKind, string> = {
  login: "Login",
  licence_key: "Licence key",
  wifi_key: "Wi-Fi key",
  bmc: "Controller account",
  other: "Other",
  ssh_key: "SSH key",
  ssh_host_key: "SSH host key",
  ca_backup: "CA backup password",
  ad_account: "Active Directory account",
};
/** The kinds a person types in; the others are made by the SSH key library, the SSH tab and the CA backups. */
const TYPED_KINDS: CredentialKind[] = ["login", "licence_key", "wifi_key", "bmc", "other"];

export function CredentialsPanel({ subject, id, organizationId, canManage }: { subject: "organization" | "site"; id: string; organizationId: string; canManage: boolean }) {
  const [hostKeys, setHostKeys] = useState(false);
  const list = useApi<{ items: Credential[] }>("/credentials", { subject: `${subject}:${id}`, ...(hostKeys ? { hostKeys: "1" } : {}) }, { refetchOnWindowFocus: false });
  const [editing, setEditing] = useState<Credential | "new" | null>(null);
  const [deleting, setDeleting] = useState<Credential | null>(null);
  const [reading, setReading] = useState<{ credential: Credential; purpose: "reveal" | "copy" } | null>(null);
  const toast = useToast();
  const remove = useApiMutation((c: Credential) => api.del(`/credentials/${c.id}`), {
    invalidate: ["/credentials", "/search", "/audit"],
    onSuccess: () => {
      toast.success("The credential was deleted.");
      setDeleting(null);
    },
  });
  const items = list.data?.items ?? [];
  const showUser = items.some((c) => c.canReveal);
  return (
    <Card
      title="Credentials"
      actions={
        canManage && (
          <Button size="sm" variant="primary" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setEditing("new")}>
            Add a credential
          </Button>
        )
      }
    >
      <p className="mb-3 text-sm text-muted">Secrets are sealed in the keystore. Showing or copying one asks for your second factor and a reason, and every read is recorded.</p>
      <KeystoreNotice organizationId={organizationId} className="mb-3" />
      <label className="mb-3 flex items-center gap-2 text-sm">
        <input type="checkbox" className="size-4 accent-accent" checked={hostKeys} onChange={(e) => setHostKeys(e.target.checked)} />
        Show the SSH host keys of computers
      </label>
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} compact />
      ) : items.length === 0 ? (
        <EmptyState compact icon={<KeyRound className="size-5" aria-hidden />} title="No credentials stored">
          Logins, licence keys and Wi-Fi keys for this customer go here, not in a page.
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="w-full text-sm">
            <thead>
              <tr className="text-left text-xs uppercase text-muted">
                <th className="py-1 pr-3 font-medium">Name</th>
                <th className="py-1 pr-3 font-medium">Kind</th>
                {showUser && <th className="py-1 pr-3 font-medium">User name</th>}
                <th className="py-1 pr-3 font-medium">Used on</th>
                <th className="py-1 pr-3 font-medium">Secret set</th>
                <th className="py-1 font-medium">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody className="divide-y divide-line">
              {items.map((c) => (
                <tr key={c.id}>
                  <td className="py-2 pr-3">
                    <span className="font-medium">{c.name}</span>
                    {c.url && (
                      <a href={c.url} target="_blank" rel="noopener noreferrer" className="block break-all text-xs text-accent underline">
                        {c.url}
                      </a>
                    )}
                    {c.notes && <span className="block whitespace-pre-wrap text-xs text-muted">{c.notes}</span>}
                  </td>
                  <td className="py-2 pr-3">
                    <Badge>{KIND_LABELS[c.kind]}</Badge>
                  </td>
                  {showUser && <td className="py-2 pr-3 break-all">{c.canReveal ? c.username || "—" : ""}</td>}
                  <td className="py-2 pr-3 text-xs">{c.links.length === 0 ? "—" : c.links.map((l) => l.name || l.kind).join(", ")}</td>
                  <td className="py-2 pr-3 text-xs text-muted">{c.secretSetAt ? formatDateTime(c.secretSetAt) : "Not set"}</td>
                  <td className="py-2">
                    <div className="flex justify-end gap-1">
                      {c.canReveal && c.hasSecret && (
                        <>
                          <IconButton label={`Show the secret of ${c.name}`} onClick={() => setReading({ credential: c, purpose: "reveal" })}>
                            <Eye className="size-4" aria-hidden />
                          </IconButton>
                          <IconButton label={`Copy the secret of ${c.name}`} onClick={() => setReading({ credential: c, purpose: "copy" })}>
                            <Copy className="size-4" aria-hidden />
                          </IconButton>
                        </>
                      )}
                      {c.canManage && c.kind !== "ad_account" && (
                        <>
                          <IconButton label={`Edit ${c.name}`} onClick={() => setEditing(c)}>
                            <Pencil className="size-4" aria-hidden />
                          </IconButton>
                          <IconButton label={`Delete ${c.name}`} onClick={() => setDeleting(c)}>
                            <Trash2 className="size-4" aria-hidden />
                          </IconButton>
                        </>
                      )}
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {editing && <CredentialDialog subject={subject} id={id} organizationId={organizationId} credential={editing === "new" ? null : editing} onClose={() => setEditing(null)} />}
      {reading && <RevealSecretDialog credential={reading.credential} purpose={reading.purpose} onClose={() => setReading(null)} />}
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => {
          setDeleting(null);
          remove.reset();
        }}
        onConfirm={() => deleting && remove.mutate(deleting)}
        title="Delete credential"
        confirmLabel="Delete credential"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        <p>Delete {deleting?.name} and its sealed secret? This cannot be undone.</p>
      </ConfirmDialog>
    </Card>
  );
}

function CredentialDialog({ subject, id, organizationId, credential, onClose }: { subject: "organization" | "site"; id: string; organizationId: string; credential: Credential | null; onClose: () => void }) {
  const toast = useToast();
  const [name, setName] = useState(credential?.name ?? "");
  const [kind, setKind] = useState<CredentialKind>(credential?.kind ?? "login");
  const [username, setUsername] = useState(credential?.username ?? "");
  const [url, setUrl] = useState(credential?.url ?? "");
  const [notes, setNotes] = useState(credential?.notes ?? "");
  const [secret, setSecret] = useState("");
  const [links, setLinks] = useState<CredentialLink[]>(credential?.links ?? []);
  const [adding, setAdding] = useState<"asset" | "page">("asset");
  const assets = useApi<{ items: Asset[] }>(`/organizations/${organizationId}/assets`, { limit: 200 }, { staleTime: 30_000 });
  const pages = useApi<{ items: DocPage[] }>("/pages", { subject: `${subject}:${id}` }, { staleTime: 30_000 });
  const save = useApiMutation(
    () => {
      const body: Partial<CredentialInput> & { links: { kind: "asset" | "page"; id: string }[] } = { name, kind, username, url, notes, links: links.map((l) => ({ kind: l.kind, id: l.id })) };
      if (secret !== "") body.secret = secret;
      return credential ? api.patch<Credential>(`/credentials/${credential.id}`, body) : request<Credential>("POST", "/credentials", { params: { subject: `${subject}:${id}` }, body });
    },
    {
      invalidate: ["/credentials", "/search", "/audit"],
      onSuccess: () => {
        toast.success(credential ? "The credential was saved." : "The credential was added.");
        onClose();
      },
    },
  );
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate();
  };
  const choices = adding === "asset" ? (assets.data?.items ?? []).map((a) => ({ id: a.id, name: a.name })) : (pages.data?.items ?? []).map((p) => ({ id: p.id, name: p.title }));
  return (
    <Dialog
      open
      onClose={onClose}
      size="lg"
      title={credential ? `Edit ${credential.name}` : "Add a credential"}
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" type="submit" form="credential-form" loading={save.isPending} disabled={name.trim() === "" || (!credential && secret === "")}>
            Save
          </Button>
        </>
      }
    >
      <form id="credential-form" onSubmit={submit} className="grid grid-cols-1 gap-3 md:grid-cols-2">
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={200} required />
        <SelectField label="Kind" value={kind} disabled={!TYPED_KINDS.includes(kind)} onChange={(e) => setKind(e.target.value as CredentialKind)}>
          {(TYPED_KINDS.includes(kind) ? TYPED_KINDS : [kind]).map((k) => (
            <option key={k} value={k}>
              {KIND_LABELS[k]}
            </option>
          ))}
        </SelectField>
        <TextField label="User name" value={username} onChange={(e) => setUsername(e.target.value)} maxLength={200} autoComplete="off" />
        <TextField label="Web address" hint="Where it is used, if it has a page." value={url} onChange={(e) => setUrl(e.target.value)} maxLength={2000} />
        <TextField
          label={credential ? "New secret" : "Secret"}
          hint={credential ? "Leave empty to keep the stored one. Writing a new one does not show the old one." : "Sealed in the keystore. It is not shown again unless someone reveals it."}
          type="password"
          value={secret}
          onChange={(e) => setSecret(e.target.value)}
          autoComplete="new-password"
          required={!credential}
          className="md:col-span-2"
        />
        <TextareaField label="Notes" hint="Not for secrets." value={notes} onChange={(e) => setNotes(e.target.value)} rows={3} maxLength={2000} className="md:col-span-2" />
        <div className="md:col-span-2">
          <p className="mb-1 text-xs font-medium text-muted">Used on</p>
          {links.length > 0 && (
            <ul className="mb-2 flex flex-wrap gap-1" aria-label="Links">
              {links.map((l) => (
                <li key={`${l.kind}-${l.id}`}>
                  <Badge>
                    {l.kind === "asset" ? "Asset" : "Page"}: {l.name || l.id}
                    <button type="button" aria-label={`Remove the link to ${l.name || l.id}`} className="ml-1" onClick={() => setLinks((x) => x.filter((y) => y.id !== l.id))}>
                      <X className="size-3" aria-hidden />
                    </button>
                  </Badge>
                </li>
              ))}
            </ul>
          )}
          <div className="flex flex-wrap items-end gap-2">
            <SelectField label="Link to" value={adding} onChange={(e) => setAdding(e.target.value as "asset" | "page")}>
              <option value="asset">An asset</option>
              <option value="page">A page</option>
            </SelectField>
            <SelectField
              label={adding === "asset" ? "Asset" : "Page"}
              value=""
              onChange={(e) => {
                const pick = choices.find((c) => c.id === e.target.value);
                if (pick && !links.some((l) => l.id === pick.id)) setLinks((x) => [...x, { kind: adding, id: pick.id, name: pick.name }]);
              }}
            >
              <option value="">Choose…</option>
              {choices.map((c) => (
                <option key={c.id} value={c.id}>
                  {c.name}
                </option>
              ))}
            </SelectField>
          </div>
        </div>
        <div className="md:col-span-2">
          <InlineError error={save.error} fields={["name", "kind", "username", "url", "notes", "secret", "links"]} />
        </div>
      </form>
    </Dialog>
  );
}
