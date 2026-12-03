// Password manager references at an organization or a site (ADR-0066, slice 1): where a secret is kept in the MSP's own
// password manager, never the secret. EasyRMM calls no manager: the link is opened by the person's browser. Anyone who
// may read documentation sees them; those who may edit it change them. A reference is found by its name only.

import { useEffect, useState, type FormEvent } from "react";
import { ExternalLink, Pencil, Plus, Trash2, Vault } from "lucide-react";
import { ApiError, api, request } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { Asset } from "../../api/assetTypes";
import type { PasswordReference, PasswordReferenceInput, ReferenceManager } from "../../api/pageTypes";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, Card, EmptyState, ErrorState, IconButton, InlineError, SelectField, Spinner, TableWrap, TextareaField, TextField } from "../../components/ui";
import { SecretWarning, secretLines } from "./SecretWarning";

export const MANAGERS: [ReferenceManager, string][] = [
  ["1password", "1Password"],
  ["bitwarden", "Bitwarden"],
  ["dashlane", "Dashlane"],
  ["devolutions", "Devolutions"],
  ["keeper", "Keeper"],
  ["keepass", "KeePass"],
  ["lastpass", "LastPass"],
  ["passbolt", "Passbolt"],
  ["other", "Other"],
];

const FIELDS = ["name", "manager", "managerName", "vault", "itemName", "itemId", "url", "notes", "assets"];

function managerLabel(r: PasswordReference): string {
  return r.manager === "other" ? r.managerName : (MANAGERS.find(([v]) => v === r.manager)?.[1] ?? r.manager);
}

function fieldError(error: unknown, field: string): string | undefined {
  return error instanceof ApiError ? error.fields[field] : undefined;
}

const blank = (): PasswordReferenceInput => ({ name: "", manager: "bitwarden", managerName: "", vault: "", itemName: "", itemId: "", url: "", notes: "", assets: [] });

export function ReferencesPanel({ subject, id, organizationId, canManage }: { subject: "organization" | "site"; id: string; organizationId: string; canManage: boolean }) {
  const list = useApi<{ items: PasswordReference[] }>("/credential-references", { subject: `${subject}:${id}` }, { refetchOnWindowFocus: false });
  const [editing, setEditing] = useState<PasswordReference | "new" | null>(null);
  const [deleting, setDeleting] = useState<PasswordReference | null>(null);
  const toast = useToast();
  const remove = useApiMutation((r: PasswordReference) => api.del(`/credential-references/${r.id}`), {
    invalidate: ["/credential-references", "/search", "/audit"],
    onSuccess: () => {
      toast.success("The reference was deleted.");
      setDeleting(null);
    },
  });
  const items = list.data?.items ?? [];
  return (
    <Card
      title="Password manager references"
      actions={
        canManage && (
          <Button size="sm" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setEditing("new")}>
            Add a reference
          </Button>
        )
      }
    >
      <p className="mb-3 text-sm text-muted">Where a secret is kept in your password manager: which vault and item, and a link that opens it. No secret is stored here.</p>
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} compact />
      ) : items.length === 0 ? (
        <EmptyState compact icon={<Vault className="size-5" aria-hidden />} title="No references">
          Note which vault and item hold a customer&apos;s password, so that nobody writes the password in a note.
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="w-full text-sm" aria-label="Password manager references">
            <thead>
              <tr className="text-left text-xs uppercase text-muted">
                <th className="py-1 pr-3 font-medium">Name</th>
                <th className="py-1 pr-3 font-medium">Manager</th>
                <th className="py-1 pr-3 font-medium">Vault and item</th>
                <th className="py-1 pr-3 font-medium">For</th>
                <th className="py-1 font-medium">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody className="divide-y divide-line">
              {items.map((r) => (
                <tr key={r.id}>
                  <td className="py-2 pr-3">
                    <span className="font-medium">{r.name}</span>
                    {r.notes && <span className="block whitespace-pre-wrap text-xs text-muted">{r.notes}</span>}
                  </td>
                  <td className="py-2 pr-3">{managerLabel(r)}</td>
                  <td className="py-2 pr-3 break-words">
                    {[r.vault, r.itemName].filter(Boolean).join(" / ") || "—"}
                    {r.itemId && <span className="block font-mono text-xs text-muted">{r.itemId}</span>}
                  </td>
                  <td className="py-2 pr-3 text-xs">{r.assets.length === 0 ? "—" : r.assets.map((a) => a.name || a.kind).join(", ")}</td>
                  <td className="py-2">
                    <div className="flex justify-end gap-1">
                      {r.url && (
                        <a
                          href={r.url}
                          target="_blank"
                          rel="noopener noreferrer"
                          aria-label={`Open ${r.name} in the password manager`}
                          className="inline-flex size-8 items-center justify-center rounded-md hover:bg-hover"
                        >
                          <ExternalLink className="size-4" aria-hidden />
                        </a>
                      )}
                      {r.canManage && (
                        <>
                          <IconButton label={`Edit ${r.name}`} onClick={() => setEditing(r)}>
                            <Pencil className="size-4" aria-hidden />
                          </IconButton>
                          <IconButton label={`Delete ${r.name}`} onClick={() => setDeleting(r)}>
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
      {editing && <ReferenceDialog subject={subject} id={id} organizationId={organizationId} reference={editing === "new" ? null : editing} onClose={() => setEditing(null)} />}
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => {
          setDeleting(null);
          remove.reset();
        }}
        onConfirm={() => deleting && remove.mutate(deleting)}
        title="Delete reference"
        confirmLabel="Delete reference"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        <p>Delete the reference “{deleting?.name}”? Nothing in the password manager changes.</p>
      </ConfirmDialog>
    </Card>
  );
}

function ReferenceDialog({ subject, id, organizationId, reference, onClose }: { subject: "organization" | "site"; id: string; organizationId: string; reference: PasswordReference | null; onClose: () => void }) {
  const toast = useToast();
  const [form, setForm] = useState<PasswordReferenceInput>(blank);
  const [filter, setFilter] = useState("");
  useEffect(() => {
    if (reference) {
      const { name, manager, managerName, vault, itemName, itemId, url, notes } = reference;
      setForm({ name, manager, managerName, vault, itemName, itemId, url, notes, assets: reference.assets.map((a) => a.id) });
    } else setForm(blank());
  }, [reference]);
  const assets = useApi<{ items: Asset[] }>(`/organizations/${organizationId}/assets`, { limit: 200 }, { staleTime: 30_000 });
  const save = useApiMutation(
    (req: PasswordReferenceInput) =>
      reference
        ? api.patch<PasswordReference>(`/credential-references/${reference.id}`, req)
        : request<PasswordReference>("POST", "/credential-references", { params: { subject: `${subject}:${id}` }, body: req }),
    {
      invalidate: ["/credential-references", "/search", "/audit"],
      onSuccess: () => {
        toast.success(reference ? "Reference updated." : "Reference added.");
        onClose();
      },
    },
  );
  const set = <K extends keyof PasswordReferenceInput>(k: K, v: PasswordReferenceInput[K]) => setForm((f) => ({ ...f, [k]: v }));
  const known = new Map<string, string>((reference?.assets ?? []).map((a) => [a.id, a.name]));
  for (const a of assets.data?.items ?? []) known.set(a.id, a.name);
  const q = filter.trim().toLowerCase();
  const rows = [...known].filter(([, name]) => q === "" || name.toLowerCase().includes(q)).sort((a, b) => a[1].localeCompare(b[1]));
  const toggle = (assetId: string, on: boolean) => set("assets", on ? [...form.assets, assetId] : form.assets.filter((x) => x !== assetId));
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate(form);
  };
  return (
    <Dialog open onClose={onClose} size="lg" title={reference ? "Edit reference" : "New password manager reference"} description="Where the secret is kept. Never put the secret here.">
      <form onSubmit={submit} className="grid grid-cols-1 gap-3.5 md:grid-cols-2">
        <TextField label="Name" value={form.name} onChange={(e) => set("name", e.target.value)} error={fieldError(save.error, "name")} maxLength={200} required autoFocus className="md:col-span-2" />
        <SelectField label="Password manager" value={form.manager} onChange={(e) => set("manager", e.target.value as ReferenceManager)} error={fieldError(save.error, "manager")}>
          {MANAGERS.map(([v, label]) => (
            <option key={v} value={v}>
              {label}
            </option>
          ))}
        </SelectField>
        {form.manager === "other" ? (
          <TextField label="Manager's name" value={form.managerName} onChange={(e) => set("managerName", e.target.value)} error={fieldError(save.error, "managerName")} maxLength={200} required />
        ) : (
          <TextField label="Vault or collection" value={form.vault} onChange={(e) => set("vault", e.target.value)} error={fieldError(save.error, "vault")} maxLength={200} />
        )}
        {form.manager === "other" && <TextField label="Vault or collection" value={form.vault} onChange={(e) => set("vault", e.target.value)} error={fieldError(save.error, "vault")} maxLength={200} className="md:col-span-2" />}
        <TextField label="Item name" value={form.itemName} onChange={(e) => set("itemName", e.target.value)} error={fieldError(save.error, "itemName")} maxLength={200} />
        <TextField label="Item ID" value={form.itemId} onChange={(e) => set("itemId", e.target.value)} error={fieldError(save.error, "itemId")} maxLength={200} autoComplete="off" />
        <TextField
          label="Link that opens the item"
          hint="An https:// address, as the manager gives it, without a query or a fragment."
          value={form.url}
          onChange={(e) => set("url", e.target.value)}
          error={fieldError(save.error, "url")}
          maxLength={2000}
          className="md:col-span-2"
        />
        <TextareaField label="Notes" hint="Not for secrets." value={form.notes} onChange={(e) => set("notes", e.target.value)} error={fieldError(save.error, "notes")} rows={3} maxLength={2000} className="md:col-span-2" />
        <div className="md:col-span-2">
          <p className="mb-1 text-xs font-medium text-muted">Assets it is for</p>
          <TextField label="Find an asset" value={filter} onChange={(e) => setFilter(e.target.value)} />
          <ul aria-label="Assets" className="mt-2 max-h-40 overflow-auto rounded border border-line p-2 text-sm">
            {assets.isPending && <li className="text-muted">Loading…</li>}
            {!assets.isPending && rows.length === 0 && <li className="text-muted">No asset matches.</li>}
            {rows.map(([assetId, name]) => (
              <li key={assetId}>
                <label className="flex items-center gap-2 py-0.5">
                  <input type="checkbox" checked={form.assets.includes(assetId)} onChange={(e) => toggle(assetId, e.target.checked)} /> {name || "Unnamed asset"}
                </label>
              </li>
            ))}
          </ul>
          {fieldError(save.error, "assets") && <p className="mt-1 text-sm text-danger">{fieldError(save.error, "assets")}</p>}
        </div>
        <div className="md:col-span-2">
          <InlineError error={secretLines(save.error) ? null : save.error} fields={FIELDS} />
        </div>
        <div className="flex gap-2 md:col-span-2">
          <Button type="submit" variant="primary" loading={save.isPending} disabled={form.name.trim() === "" || (form.manager === "other" && form.managerName.trim() === "")}>
            {reference ? "Save changes" : "Add reference"}
          </Button>
          <Button type="button" onClick={onClose}>
            Cancel
          </Button>
        </div>
      </form>
      <SecretWarning error={save.error} text={form.notes} what="the notes" saving={save.isPending} onBack={() => save.reset()} onConfirm={() => save.mutate({ ...form, acknowledgeSecrets: true })} />
    </Dialog>
  );
}
