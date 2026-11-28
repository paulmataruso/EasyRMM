import { useState, type FormEvent } from "react";
import { PackageSearch, Pencil, Plus, Trash2 } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApiMutation, useList, useOrganizations } from "../../api/hooks";
import type { CatalogEntry, CatalogEntryInput, SoftwareSource } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { OrganizationSelect } from "../../components/Filters";
import { useToast } from "../../components/Toast";
import { Badge, Button, EmptyState, ErrorState, Field, IconButton, InlineError, Select, Spinner, TableWrap, TextField, TextareaField, Toolbar } from "../../components/ui";
import { useUrlState } from "../../lib/urlState";
import { SOURCES, sourceLabel } from "./softwareCatalogText";

const PATHS = ["/software/catalog", "/software/policies"];

export function CatalogTab() {
  const url = useUrlState();
  const organizationId = url.get("organizationId");
  const orgs = useOrganizations();
  const list = useList<CatalogEntry>("/software/catalog", organizationId ? { organizationId } : undefined, { keepPrevious: true });
  const [editing, setEditing] = useState<CatalogEntry | "new" | null>(null);
  const [deleting, setDeleting] = useState<CatalogEntry | null>(null);
  const orgName = (id: string) => orgs.items.find((o) => o.id === id)?.name ?? "";

  const toggle = useApiMutation(
    (e: CatalogEntry) =>
      api.put<CatalogEntry>(`/software/catalog/${e.id}`, {
        organizationId: e.organizationId,
        name: e.name,
        identifier: e.identifier,
        source: e.source,
        versionConstraint: e.versionConstraint,
        installCommand: e.installCommand,
        uninstallCommand: e.uninstallCommand,
        notes: e.notes,
        enabled: !e.enabled,
      } satisfies CatalogEntryInput),
    { invalidate: PATHS },
  );
  const remove = useApiMutation((e: CatalogEntry) => api.del(`/software/catalog/${e.id}`), { invalidate: PATHS, onSuccess: () => setDeleting(null) });

  const add = (
    <Button variant="primary" onClick={() => setEditing("new")}>
      <Plus className="size-4" aria-hidden />
      Add package
    </Button>
  );
  return (
    <>
      <Toolbar>
        <OrganizationSelect value={organizationId} onChange={(v) => url.set({ organizationId: v })} className="max-w-64" />
        <div className="ml-auto">{add}</div>
      </Toolbar>
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : list.items.length === 0 ? (
        <EmptyState title="The catalog is empty" icon={<PackageSearch className="size-8" aria-hidden />} action={add}>
          Add the packages you manage, then write policies to install or remove them.
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th>Name</th>
                <th>Package</th>
                <th className="hidden md:table-cell">Organization</th>
                <th>Status</th>
                <th className="w-0">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {list.items.map((e) => (
                <tr key={e.id}>
                  <td>
                    <div className="font-medium text-fg">{e.name}</div>
                    {e.notes && <div className="max-w-md truncate text-xs text-muted">{e.notes}</div>}
                  </td>
                  <td>
                    <div className="font-mono text-xs">{e.identifier}</div>
                    <div className="text-xs text-muted">
                      {sourceLabel(e.source)}
                      {e.versionConstraint ? ` · ${e.versionConstraint}` : ""}
                    </div>
                  </td>
                  <td className="hidden md:table-cell">{orgName(e.organizationId)}</td>
                  <td>{e.enabled ? <Badge tone="ok">On</Badge> : <Badge>Off</Badge>}</td>
                  <td>
                    <div className="flex items-center gap-1">
                      <label className="flex items-center gap-1 text-xs text-muted">
                        <input
                          type="checkbox"
                          className="size-4 accent-accent"
                          checked={e.enabled}
                          disabled={toggle.isPending}
                          onChange={() => toggle.mutate(e)}
                          aria-label={`Enabled: ${e.name}`}
                        />
                        On
                      </label>
                      <IconButton label={`Edit ${e.name}`} onClick={() => setEditing(e)}>
                        <Pencil className="size-4" aria-hidden />
                      </IconButton>
                      <IconButton label={`Delete ${e.name}`} onClick={() => setDeleting(e)}>
                        <Trash2 className="size-4" aria-hidden />
                      </IconButton>
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {toggle.isError && <InlineError error={toggle.error} />}
      {editing && <EntryDialog entry={editing === "new" ? null : editing} defaultOrganizationId={organizationId} onClose={() => setEditing(null)} />}
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && remove.mutate(deleting)}
        title="Delete package?"
        confirmLabel="Delete"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        {deleting?.name} and the policies that use it are deleted. Software already on devices stays.
      </ConfirmDialog>
    </>
  );
}

function EntryDialog({ entry, defaultOrganizationId, onClose }: { entry: CatalogEntry | null; defaultOrganizationId: string; onClose: () => void }) {
  const toast = useToast();
  const orgs = useOrganizations();
  const [organizationId, setOrganizationId] = useState(entry?.organizationId ?? defaultOrganizationId);
  const [name, setName] = useState(entry?.name ?? "");
  const [identifier, setIdentifier] = useState(entry?.identifier ?? "");
  const [source, setSource] = useState<SoftwareSource>(entry?.source ?? "winget");
  const [versionConstraint, setVersionConstraint] = useState(entry?.versionConstraint ?? "");
  const [installCommand, setInstallCommand] = useState(entry?.installCommand ?? "");
  const [uninstallCommand, setUninstallCommand] = useState(entry?.uninstallCommand ?? "");
  const [notes, setNotes] = useState(entry?.notes ?? "");
  const [enabled, setEnabled] = useState(entry?.enabled ?? true);

  const save = useApiMutation(
    (input: CatalogEntryInput) => (entry ? api.put<CatalogEntry>(`/software/catalog/${entry.id}`, input) : api.post<CatalogEntry>("/software/catalog", input)),
    {
      invalidate: PATHS,
      onSuccess: (e) => {
        toast.success(`Saved ${e.name}.`);
        onClose();
      },
    },
  );

  function submit(ev: FormEvent) {
    ev.preventDefault();
    save.mutate({ organizationId, name, identifier, source, versionConstraint, installCommand, uninstallCommand, notes, enabled });
  }

  return (
    <Dialog open onClose={onClose} title={entry ? `Edit ${entry.name}` : "Add package"} size="lg">
      <form onSubmit={submit} className="flex flex-col gap-4">
        {!entry && (
          <Field label="Organization" htmlFor="sw-org" required error={fieldError(save.error, "organizationId")}>
            <Select id="sw-org" value={organizationId} onChange={(e) => setOrganizationId(e.target.value)} required>
              <option value="">Choose…</option>
              {orgs.items.map((o) => (
                <option key={o.id} value={o.id}>
                  {o.name}
                </option>
              ))}
            </Select>
          </Field>
        )}
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} required maxLength={200} error={fieldError(save.error, "name")} />
        <div className="grid gap-4 sm:grid-cols-2">
          <Field label="Source" htmlFor="sw-source" required error={fieldError(save.error, "source")}>
            <Select id="sw-source" value={source} onChange={(e) => setSource(e.target.value as SoftwareSource)}>
              {SOURCES.map((s) => (
                <option key={s.id} value={s.id}>
                  {s.label}
                </option>
              ))}
            </Select>
          </Field>
          <TextField
            label="Package ID"
            value={identifier}
            onChange={(e) => setIdentifier(e.target.value)}
            required
            maxLength={128}
            hint="As the package manager writes it, such as Mozilla.Firefox or jq."
            error={fieldError(save.error, "identifier")}
          />
        </div>
        <TextField
          label="Version"
          value={versionConstraint}
          onChange={(e) => setVersionConstraint(e.target.value)}
          maxLength={64}
          hint="Leave empty for the newest. Otherwise installs and updates use this version."
          error={fieldError(save.error, "versionConstraint")}
        />
        <TextField
          label="Install command (note)"
          value={installCommand}
          onChange={(e) => setInstallCommand(e.target.value)}
          maxLength={1000}
          hint="A reminder for technicians. Policies never run it."
        />
        <TextField label="Uninstall command (note)" value={uninstallCommand} onChange={(e) => setUninstallCommand(e.target.value)} maxLength={1000} />
        <TextareaField label="Notes" value={notes} onChange={(e) => setNotes(e.target.value)} maxLength={4000} rows={3} />
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" className="size-4 accent-accent" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} />
          Enabled
        </label>
        <InlineError error={save.error} fields={["organizationId", "name", "source", "identifier", "versionConstraint"]} />
        <div className="flex justify-end gap-2">
          <Button type="button" onClick={onClose}>
            Close
          </Button>
          <Button type="submit" variant="primary" loading={save.isPending}>
            Save
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
