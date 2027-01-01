import { useState, type FormEvent } from "react";
import { Download, FileDown, ListChecks, PackageSearch, Pencil, Plus, Send, Trash2, Upload } from "lucide-react";
import { api, apiUrl, fieldError } from "../../api/client";
import { useApi, useApiMutation, useList, useOrganizations } from "../../api/hooks";
import type { CatalogEntry, CatalogEntryInput, InstallerType, OfficeOptions, OfficeRequest, PackageUploadMeta, SoftwareSource } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { ScopeNote, useNodeScope } from "../../components/ScopeNote";
import { OrganizationSelect } from "../../components/Filters";
import { useToast } from "../../components/Toast";
import { Badge, Button, EmptyState, ErrorState, Field, IconButton, InlineError, Select, Spinner, TableWrap, TextField, TextareaField, Toolbar } from "../../components/ui";
import { PackageIdPicker } from "../../components/PackageIdPicker";
import { useUrlState } from "../../lib/urlState";
import { InstallOfficeButton, OfficeWizard, type OfficeCatalogTarget } from "./OfficeWizard";
import { ADD_SOURCES, formatBytes, packageFileProblem, sourceLabel, PACKAGE_EXTENSIONS, signerText } from "./softwareCatalogText";
import { InstallSettings, NO_SETTINGS, type InstallSettingsValue } from "./InstallSettings";
import { DeployDialog, ResultsDialog } from "./PackageDeploy";

const PATHS = ["/software/catalog", "/software/policies"];

/**
 * The catalog's list and its row actions. With `office` it is the Microsoft Office tab: the same list and rows,
 * only the Office packages, and the toolbar that makes and installs them (ADR-0105).
 */
export function CatalogTab({ office: officeTab = false }: { office?: boolean } = {}) {
  const url = useUrlState();
  // The catalog is the organization's, so a site, group or computer shows its organization's (ADR-0143 M7).
  const scope = useNodeScope();
  const organizationId = scope.organizationId;
  const orgs = useOrganizations();
  const list = useList<CatalogEntry>("/software/catalog", organizationId ? { organizationId } : undefined, { keepPrevious: true });
  const [editing, setEditing] = useState<CatalogEntry | "new" | null>(null);
  const [uploading, setUploading] = useState(false);
  const [deploying, setDeploying] = useState<CatalogEntry | null>(null);
  const [results, setResults] = useState<CatalogEntry | null>(null);
  // An Office package is made and edited in the Office wizard, not in the form for the other sources.
  const [office, setOffice] = useState<OfficeCatalogTarget | null>(null);
  const [deleting, setDeleting] = useState<CatalogEntry | null>(null);
  const rows = officeTab ? list.items.filter((e) => e.source === "office") : list.items;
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
        ...(e.officeConfig ? { office: e.officeConfig } : {}),
      } satisfies CatalogEntryInput),
    { invalidate: PATHS },
  );
  // A private package goes with its file, and is audited as a package.
  const remove = useApiMutation(
    (e: CatalogEntry) => api.del(e.source === "private" ? `/software/packages/${e.id}` : `/software/catalog/${e.id}`),
    { invalidate: PATHS, onSuccess: () => setDeleting(null) },
  );

  const add = officeTab ? (
    <>
      <Button onClick={() => setOffice({ entry: null, organizationId })}>
        <Plus className="size-4" aria-hidden />
        Add Office package
      </Button>
      <InstallOfficeButton variant="primary" />
    </>
  ) : (
    <>
      <Button onClick={() => setUploading(true)}>
        <Upload className="size-4" aria-hidden />
        Upload package
      </Button>
      <Button variant="primary" onClick={() => setEditing("new")}>
        <Plus className="size-4" aria-hidden />
        Add package
      </Button>
    </>
  );
  return (
    <>
      <Toolbar>
        <OrganizationSelect value={organizationId} onChange={(v) => url.set({ organizationId: v, siteId: null, groupId: null, deviceId: null })} className="max-w-64" />
        <div className="ml-auto flex items-center gap-2">{add}</div>
      </Toolbar>
      {(scope.level === "site" || scope.level === "group" || scope.level === "device") && (
        <ScopeNote>
          {officeTab ? "Office packages belong" : "The catalog belongs"} to an organization: these are all of {scope.organizationName}'s packages.
        </ScopeNote>
      )}
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : rows.length === 0 ? (
        officeTab ? (
          <EmptyState title="No Office packages" icon={<FileDown className="size-8" aria-hidden />} action={add}>
            An Office package holds your choices: edition, apps, channel, language and licence. Install Office puts it on computers.
          </EmptyState>
        ) : (
          <EmptyState title="The catalog is empty" icon={<PackageSearch className="size-8" aria-hidden />} action={add}>
            Add the packages you manage, then write policies to install or remove them.
          </EmptyState>
        )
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
              {rows.map((e) => (
                <tr key={e.id}>
                  <td>
                    <div className="flex items-center gap-2 font-medium text-fg">
                      {e.name}
                      {e.source === "private" && <Badge tone="info">Private</Badge>}
                      {e.officeOdt && <Badge tone="info">Office Deployment Tool</Badge>}
                      {e.source === "office" && <Badge tone="info">Office</Badge>}
                    </div>
                    {e.notes && <div className="max-w-md truncate text-xs text-muted">{e.notes}</div>}
                  </td>
                  <td>
                    {e.source === "office" && e.officeConfig ? <OfficeSummary config={e.officeConfig} /> : null}
                    <div className="font-mono text-xs">{e.identifier}</div>
                    <div className="text-xs text-muted">
                      {sourceLabel(e.source)}
                      {e.versionConstraint ? ` · ${e.versionConstraint}` : ""}
                      {e.source === "private" && e.fileSize ? ` · ${formatBytes(e.fileSize)}` : ""}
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
                      {e.source === "private" && !e.officeOdt && (
                        <>
                          <IconButton label={`Deploy ${e.name}`} onClick={() => setDeploying(e)}>
                            <Send className="size-4" aria-hidden />
                          </IconButton>
                          <IconButton label={`Results for ${e.name}`} onClick={() => setResults(e)}>
                            <ListChecks className="size-4" aria-hidden />
                          </IconButton>
                        </>
                      )}
                      {e.source === "private" && (
                        <a
                          href={apiUrl(`/software/packages/${e.id}/download`)}
                          aria-label={`Download ${e.name}`}
                          title="Download"
                          className="inline-flex size-8 items-center justify-center rounded-md text-muted hover:bg-hover hover:text-fg"
                        >
                          <Download className="size-4" aria-hidden />
                        </a>
                      )}
                      <IconButton label={`Edit ${e.name}`} onClick={() => (e.source === "office" ? setOffice({ entry: e, organizationId: e.organizationId }) : setEditing(e))}>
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
      {deploying && <DeployDialog entry={deploying} onClose={() => setDeploying(null)} />}
      {results && <ResultsDialog entry={results} onClose={() => setResults(null)} />}
      {uploading && <UploadDialog defaultOrganizationId={organizationId} onClose={() => setUploading(false)} />}
      {editing && (
        <EntryDialog
          entry={editing === "new" ? null : editing}
          defaultOrganizationId={organizationId}
          onClose={() => setEditing(null)}
          onOffice={(org) => {
            setEditing(null);
            setOffice({ entry: null, organizationId: org });
          }}
        />
      )}
      {office && <OfficeWizard open onClose={() => setOffice(null)} catalog={office} />}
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
        {deleting?.source === "private"
          ? `${deleting.name} and its uploaded file are deleted. It is refused while a policy, a scheduled task or an unfinished job uses it. Software already on devices stays.`
          : `${deleting?.name} and the policies that use it are deleted. Software already on devices stays.`}
      </ConfirmDialog>
    </>
  );
}

function EntryDialog({ entry, defaultOrganizationId, onClose, onOffice }: { entry: CatalogEntry | null; defaultOrganizationId: string; onClose: () => void; onOffice: (organizationId: string) => void }) {
  const toast = useToast();
  const orgs = useOrganizations();
  const [organizationId, setOrganizationId] = useState(entry?.organizationId ?? defaultOrganizationId);
  const [name, setName] = useState(entry?.name ?? "");
  const [identifier, setIdentifier] = useState(entry?.identifier ?? "");
  const [source, setSource] = useState<SoftwareSource>(entry?.source ?? "winget");
  const isPrivate = entry?.source === "private";
  const [versionConstraint, setVersionConstraint] = useState(entry?.versionConstraint ?? "");
  const [installCommand, setInstallCommand] = useState(entry?.installCommand ?? "");
  const [uninstallCommand, setUninstallCommand] = useState(entry?.uninstallCommand ?? "");
  const [notes, setNotes] = useState(entry?.notes ?? "");
  const [enabled, setEnabled] = useState(entry?.enabled ?? true);
  const [settings, setSettings] = useState<InstallSettingsValue>({
    installArgs: entry?.installArgs ?? "",
    uninstallRun: entry?.uninstallRun ?? "",
    detectKind: entry?.detectKind ?? "program",
    detectValue: entry?.detectValue ?? "",
  });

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
    save.mutate({ organizationId, name, identifier, source, versionConstraint, installCommand, uninstallCommand, notes, enabled, ...(isPrivate && !entry?.officeOdt ? settings : {}) });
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
        {isPrivate && entry && <PackageFacts entry={entry} />}
        {isPrivate && entry?.installerType && !entry.officeOdt && (
          <InstallSettings type={entry.installerType} value={settings} onChange={setSettings} error={save.error} />
        )}
        {!isPrivate && (
        <div className="grid gap-4 sm:grid-cols-2">
          <Field label="Source" htmlFor="sw-source" required error={fieldError(save.error, "source")}>
            <Select
              id="sw-source"
              value={source}
              onChange={(e) => {
                const next = e.target.value as SoftwareSource;
                // Office has its own steps: the wizard takes over from here.
                if (next === "office") onOffice(organizationId);
                else setSource(next);
              }}
            >
              {ADD_SOURCES.map((s) => (
                <option key={s.id} value={s.id}>
                  {s.label}
                </option>
              ))}
            </Select>
          </Field>
          <PackageIdPicker
            source={source === "private" || source === "office" ? "choco" : source}
            value={identifier}
            onChange={setIdentifier}
            required
            hint="As the package manager writes it, such as Mozilla.Firefox or jq."
            error={fieldError(save.error, "identifier")}
          />
        </div>
        )}
        <TextField
          label="Version"
          value={versionConstraint}
          onChange={(e) => setVersionConstraint(e.target.value)}
          maxLength={64}
          hint="Leave empty for the newest. Otherwise installs and updates use this version."
          error={fieldError(save.error, "versionConstraint")}
        />
        {!isPrivate && (
          <>
            <TextField
              label="Install command (note)"
              value={installCommand}
              onChange={(e) => setInstallCommand(e.target.value)}
              maxLength={1000}
              hint="A reminder for technicians. Policies never run it."
            />
            <TextField label="Uninstall command (note)" value={uninstallCommand} onChange={(e) => setUninstallCommand(e.target.value)} maxLength={1000} />
          </>
        )}
        <TextareaField label="Notes" value={notes} onChange={(e) => setNotes(e.target.value)} maxLength={4000} rows={3} />
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" className="size-4 accent-accent" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} />
          Enabled
        </label>
        <InlineError error={save.error} fields={["organizationId", "name", "source", "identifier", "versionConstraint", "installArgs", "uninstallRun", "detectKind", "detectValue"]} />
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

/** A private package's file: what it is, how big, and the hash agents check it against. */
function PackageFacts({ entry }: { entry: CatalogEntry }) {
  return (
    <dl className="grid gap-x-4 gap-y-1 rounded-md border border-line bg-raised p-3 text-sm sm:grid-cols-[auto_1fr]">
      <dt className="text-muted">Installer</dt>
      <dd>.{entry.installerType}</dd>
      <dt className="text-muted">Size</dt>
      <dd>{entry.fileSize ? `${formatBytes(entry.fileSize)} (${entry.fileSize.toLocaleString("en-US")} bytes)` : "Unknown"}</dd>
      <dt className="text-muted">SHA-256</dt>
      <dd className="break-all font-mono text-xs">{entry.sha256}</dd>
      <dt className="text-muted">Signer</dt>
      <dd>{signerText(entry)}</dd>
      <dt className="text-muted">Program name</dt>
      <dd className="font-mono text-xs">{entry.identifier}</dd>
    </dl>
  );
}

/** Uploads an installer to the server (ADR-0092): the file, with the details policies need. */
function UploadDialog({ defaultOrganizationId, onClose }: { defaultOrganizationId: string; onClose: () => void }) {
  const toast = useToast();
  const orgs = useOrganizations();
  const [organizationId, setOrganizationId] = useState(defaultOrganizationId);
  const [file, setFile] = useState<File | null>(null);
  const [name, setName] = useState("");
  const [identifier, setIdentifier] = useState("");
  const [version, setVersion] = useState("");
  const [notes, setNotes] = useState("");
  const [sha256, setSha256] = useState("");
  const [officeOdt, setOfficeOdt] = useState(false);
  const [settings, setSettings] = useState<InstallSettingsValue>(NO_SETTINGS);
  const problem = file ? packageFileProblem(file) : null;

  const upload = useApiMutation(
    (v: { file: File; meta: PackageUploadMeta }) => {
      // The details first, so that the server can check the file as it arrives.
      const form = new FormData();
      form.append("metadata", new Blob([JSON.stringify(v.meta)], { type: "application/json" }));
      form.append("file", v.file, v.file.name);
      return api.postForm<CatalogEntry>("/software/packages", form);
    },
    {
      invalidate: PATHS,
      onSuccess: (e) => {
        toast.success(`Uploaded ${e.name}.`);
        onClose();
      },
    },
  );

  // Only an .exe can be the Office Deployment Tool; its program name is not asked for (nothing is installed from it).
  const odt = officeOdt && !!file && /\.exe$/i.test(file.name);
  const type = file && !problem ? (file.name.toLowerCase().split(".").pop() as InstallerType) : null;
  function pick(f: File | null) {
    setFile(f);
    setSettings(NO_SETTINGS);
    if (f && !name) setName(f.name.replace(/\.[^.]+$/, ""));
  }

  function submit(ev: FormEvent) {
    ev.preventDefault();
    if (!file || problem) return;
    upload.mutate({ file, meta: { organizationId, name, identifier, version, notes, sha256: sha256.trim(), ...(odt ? { officeOdt: true } : settings) } });
  }

  return (
    <Dialog open onClose={onClose} title="Upload package" size="lg" dismissible={!upload.isPending}>
      <form onSubmit={submit} className="flex flex-col gap-4">
        <Field label="Organization" htmlFor="pkg-org" required error={fieldError(upload.error, "organizationId")}>
          <Select id="pkg-org" value={organizationId} onChange={(e) => setOrganizationId(e.target.value)} required>
            <option value="">Choose…</option>
            {orgs.items.map((o) => (
              <option key={o.id} value={o.id}>
                {o.name}
              </option>
            ))}
          </Select>
        </Field>
        <Field
          label="Installer file"
          htmlFor="pkg-file"
          required
          hint={`${PACKAGE_EXTENSIONS.join(", ")} up to 500 MB. Devices download it from this server.`}
          error={problem ?? fieldError(upload.error, "file")}
        >
          <input id="pkg-file" type="file" accept={PACKAGE_EXTENSIONS.join(",")} onChange={(e) => pick(e.target.files?.[0] ?? null)} />
        </Field>
        {file && !problem && <p className="text-xs text-muted">{formatBytes(file.size)}</p>}
        {file && /\.exe$/i.test(file.name) && (
          <label className="flex items-start gap-2 text-sm">
            <input
              type="checkbox"
              checked={officeOdt}
              onChange={(e) => {
                setOfficeOdt(e.target.checked);
                if (e.target.checked && !identifier) setIdentifier("Office Deployment Tool");
              }}
              className="mt-0.5 size-4 accent-accent"
            />
            <span>
              <span className="block font-medium">This is the Office Deployment Tool</span>
              <span className="block text-xs text-muted">
                Office installs use it when a computer cannot get Microsoft's download. The computer checks that Microsoft signed it before running it. One per organization.
              </span>
            </span>
          </label>
        )}
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} required maxLength={200} error={fieldError(upload.error, "name")} />
        <div className="grid gap-4 sm:grid-cols-2">
          {type !== "msix" && <TextField
            label="Program name"
            value={identifier}
            onChange={(e) => setIdentifier(e.target.value)}
            required
            maxLength={128}
            hint="As devices list it once installed: the name in Installed apps, or the .deb or .rpm package name."
            error={fieldError(upload.error, "identifier")}
          />}
          <TextField label="Version" value={version} onChange={(e) => setVersion(e.target.value)} maxLength={64} error={fieldError(upload.error, "version")} />
        </div>
        {type && !odt && <InstallSettings type={type} value={settings} onChange={setSettings} error={upload.error} />}
        <TextField
          label="SHA-256 (optional)"
          value={sha256}
          onChange={(e) => setSha256(e.target.value)}
          maxLength={64}
          hint="If you have the file's published hash, enter it and the upload is refused when they differ."
          error={fieldError(upload.error, "sha256")}
        />
        <TextareaField label="Notes" value={notes} onChange={(e) => setNotes(e.target.value)} maxLength={4000} rows={3} />
        <InlineError error={upload.error} fields={["organizationId", "file", "name", "identifier", "version", "sha256", "officeOdt", "installArgs", "uninstallRun", "detectKind", "detectValue"]} />
        <div className="flex justify-end gap-2">
          <Button type="button" onClick={onClose} disabled={upload.isPending}>
            Close
          </Button>
          <Button type="submit" variant="primary" loading={upload.isPending} disabled={!file || problem !== null}>
            Upload
          </Button>
        </div>
      </form>
    </Dialog>
  );
}

/** A saved Office package in words: what it installs and how, read-only (edit it in the wizard). */
function OfficeSummary({ config }: { config: OfficeRequest }) {
  const options = useApi<OfficeOptions>("/software/office/options", undefined, { staleTime: 60_000 });
  const name = (id: string) => options.data?.products.find((p) => p.id === id)?.name ?? id;
  const channel = options.data?.channels.find((ch) => ch.id === config.channel)?.name ?? config.channel;
  const parts = [
    config.products.map(name).join(" and "),
    channel,
    config.version ? `build ${config.version}` : "newest build",
    `${config.edition ?? "64"}-bit`,
    (config.languages ?? []).join(", "),
    config.activation.mode === "kms" ? (config.activation.kmsHost ? `KMS ${config.activation.kmsHost}` : "KMS found through DNS") : "users sign in",
  ].filter((x) => x);
  return <div className="max-w-md text-xs text-muted">{parts.join(" · ")}</div>;
}
