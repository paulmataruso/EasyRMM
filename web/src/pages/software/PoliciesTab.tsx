import { useState, type FormEvent } from "react";
import { Pencil, Play, Plus, ScrollText, Trash2 } from "lucide-react";
import { Link } from "react-router";
import { api, fieldError } from "../../api/client";
import { useApiMutation, useList, useSites } from "../../api/hooks";
import type { CatalogEntry, DeviceGroup, SoftwareApplyResult, SoftwarePolicy, SoftwarePolicyAction, SoftwarePolicyInput, SoftwarePolicyScope } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Badge, Button, EmptyState, ErrorState, Field, IconButton, InlineError, Select, Spinner, TableWrap } from "../../components/ui";
import { formatDateTime, formatRelative, plural } from "../../lib/format";
import { CheckInInstalls } from "./CheckInInstalls";
import { ACTIONS, actionLabel, sourceLabel } from "./softwareCatalogText";

const PATHS = ["/software/policies", "/software/devices", "/jobs"];

function where(p: SoftwarePolicy): string {
  if (p.scope === "group") return `Group ${p.groupName} (${p.siteName})`;
  if (p.scope === "site") return `Site ${p.siteName}`;
  return "Whole organization";
}

/** A job's action as a policy action: a job uninstalls and upgrades where a policy removes and updates. */
function policyAction(jobAction: string): SoftwarePolicyAction {
  return jobAction === "uninstall" ? "remove" : jobAction === "upgrade" ? "update" : "install";
}

export function PoliciesTab() {
  const toast = useToast();
  const list = useList<SoftwarePolicy>("/software/policies", undefined, { keepPrevious: true });
  const entries = useList<CatalogEntry>("/software/catalog");
  const [editing, setEditing] = useState<SoftwarePolicy | "new" | null>(null);
  const [deleting, setDeleting] = useState<SoftwarePolicy | null>(null);
  const [applied, setApplied] = useState<{ policy: SoftwarePolicy; result: SoftwareApplyResult } | null>(null);

  const toggle = useApiMutation((p: SoftwarePolicy) => api.put<SoftwarePolicy>(`/software/policies/${p.id}`, toInput(p, { enabled: !p.enabled })), { invalidate: PATHS });
  const apply = useApiMutation((p: SoftwarePolicy) => api.post<SoftwareApplyResult>(`/software/policies/${p.id}/apply`).then((result) => ({ policy: p, result })), {
    invalidate: PATHS,
    onSuccess: (r) => {
      setApplied(r);
      toast.success(r.result.devices === 0 ? "Nothing to do: every device is already as the policy asks." : `Started ${plural(r.result.devices, "device")}.`);
    },
  });
  const remove = useApiMutation((p: SoftwarePolicy) => api.del(`/software/policies/${p.id}`), { invalidate: PATHS, onSuccess: () => setDeleting(null) });

  const add = (
    <Button variant="primary" onClick={() => setEditing("new")} disabled={entries.items.length === 0}>
      <Plus className="size-4" aria-hidden />
      New policy
    </Button>
  );
  return (
    <>
      <CheckInInstalls />
      <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
        <p className="max-w-3xl text-sm text-muted">
          A policy installs, updates or removes a catalog package on the devices of an organization, a site or a device group. Applying one creates software
          jobs for the devices that need it; devices on another platform or without an agent are skipped.
        </p>
        {add}
      </div>
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : list.items.length === 0 ? (
        <EmptyState title="No policies" icon={<ScrollText className="size-8" aria-hidden />}>
          {entries.items.length === 0 ? "Add a package to the catalog first." : "Choose a package, what to do with it and where."}
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th>Package</th>
                <th>Action</th>
                <th className="hidden md:table-cell">Where</th>
                <th>Last applied</th>
                <th className="w-0">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {list.items.map((p) => (
                <tr key={p.id}>
                  <td>
                    <div className="font-medium text-fg">{p.entryName}</div>
                    <div className="text-xs text-muted">
                      {p.identifier} · {sourceLabel(p.source)}
                      {!p.entryEnabled && " · package off"}
                    </div>
                  </td>
                  <td>
                    <Badge tone={p.action === "remove" ? "danger" : "accent"}>{actionLabel(p.action)}</Badge> {!p.enabled && <Badge>Off</Badge>}{" "}
                    {p.autoInstall && <Badge tone="info">On check-in</Badge>}
                  </td>
                  <td className="hidden md:table-cell">{where(p)}</td>
                  <td title={p.lastAppliedAt ? formatDateTime(p.lastAppliedAt) : undefined}>
                    {p.lastAppliedAt ? `${formatRelative(p.lastAppliedAt)} · ${plural(p.lastAppliedDevices ?? 0, "device")}` : "Never"}
                  </td>
                  <td>
                    <div className="flex items-center gap-1">
                      <label className="flex items-center gap-1 text-xs text-muted">
                        <input
                          type="checkbox"
                          className="size-4 accent-accent"
                          checked={p.enabled}
                          disabled={toggle.isPending}
                          onChange={() => toggle.mutate(p)}
                          aria-label={`Enabled: ${p.entryName} ${actionLabel(p.action)}`}
                        />
                        On
                      </label>
                      <IconButton
                        label={`Apply ${p.entryName} ${actionLabel(p.action)} now`}
                        disabled={apply.isPending || !p.enabled || !p.entryEnabled}
                        onClick={() => apply.mutate(p)}
                      >
                        <Play className="size-4" aria-hidden />
                      </IconButton>
                      <IconButton label={`Edit ${p.entryName} ${actionLabel(p.action)}`} onClick={() => setEditing(p)}>
                        <Pencil className="size-4" aria-hidden />
                      </IconButton>
                      <IconButton label={`Delete ${p.entryName} ${actionLabel(p.action)}`} onClick={() => setDeleting(p)}>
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
      {applied && applied.result.jobs.length > 0 && (
        <p className="mt-3 text-sm text-muted" role="status">
          {applied.policy.entryName}:{" "}
          {applied.result.jobs.map((j, i) => (
            <span key={j.jobId}>
              {i > 0 && ", "}
              <Link className="text-accent hover:underline" to={`/jobs/${j.jobId}`}>
                {actionLabel(policyAction(j.action))} on {plural(j.devices, "device")}
              </Link>
            </span>
          ))}
          .
        </p>
      )}
      {applied && (applied.result.blocked ?? 0) > 0 && (
        <p className="mt-3 text-sm text-muted" role="status">
          {applied.policy.entryName}: {plural(applied.result.blocked ?? 0, "computer")} left out. Their last run was refused or is still going; they are tried again once they report new inventory.
        </p>
      )}
      {toggle.isError && <InlineError error={toggle.error} />}
      {apply.isError && <InlineError error={apply.error} />}
      {editing && <PolicyDialog policy={editing === "new" ? null : editing} entries={entries.items} onClose={() => setEditing(null)} />}
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && remove.mutate(deleting)}
        title="Delete policy?"
        confirmLabel="Delete"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        {deleting?.entryName} will no longer be {deleting?.action === "remove" ? "removed" : deleting?.action === "update" ? "updated" : "installed"} by this
        policy. Software already on devices stays.
      </ConfirmDialog>
    </>
  );
}

function toInput(p: SoftwarePolicy, over: Partial<SoftwarePolicyInput> = {}): SoftwarePolicyInput {
  return { catalogEntryId: p.catalogEntryId, scope: p.scope, siteId: p.siteId, groupId: p.groupId, action: p.action, enabled: p.enabled, autoInstall: p.autoInstall, ...over };
}

function PolicyDialog({ policy, entries, onClose }: { policy: SoftwarePolicy | null; entries: CatalogEntry[]; onClose: () => void }) {
  const toast = useToast();
  const [catalogEntryId, setCatalogEntryId] = useState(policy?.catalogEntryId ?? entries[0]?.id ?? "");
  const [action, setAction] = useState<SoftwarePolicyAction>(policy?.action ?? "install");
  const [scope, setScope] = useState<SoftwarePolicyScope>(policy?.scope ?? "org");
  const [siteId, setSiteId] = useState(policy?.siteId ?? "");
  const [groupId, setGroupId] = useState(policy?.groupId ?? "");
  const [enabled, setEnabled] = useState(policy?.enabled ?? true);
  const [autoInstall, setAutoInstall] = useState(policy?.autoInstall ?? false);
  const organizationId = entries.find((e) => e.id === catalogEntryId)?.organizationId ?? "";
  const sites = useSites(scope !== "org" ? organizationId : null);
  const groups = useList<DeviceGroup>(scope === "group" && siteId ? `/sites/${siteId}/device-groups` : null);

  const save = useApiMutation(
    (input: SoftwarePolicyInput) => (policy ? api.put<SoftwarePolicy>(`/software/policies/${policy.id}`, input) : api.post<SoftwarePolicy>("/software/policies", input)),
    {
      invalidate: PATHS,
      onSuccess: () => {
        toast.success("Saved the policy.");
        onClose();
      },
    },
  );

  function submit(e: FormEvent) {
    e.preventDefault();
    save.mutate({ catalogEntryId, scope, siteId: scope === "org" ? null : siteId || null, groupId: scope === "group" ? groupId || null : null, action, enabled, autoInstall: action === "install" && autoInstall });
  }

  return (
    <Dialog open onClose={onClose} title={policy ? "Edit policy" : "New policy"} size="lg">
      <form onSubmit={submit} className="flex flex-col gap-4">
        <Field label="Package" htmlFor="sp-entry" required error={fieldError(save.error, "catalogEntryId")}>
          <Select
            id="sp-entry"
            value={catalogEntryId}
            onChange={(e) => {
              setCatalogEntryId(e.target.value);
              setSiteId("");
              setGroupId("");
            }}
            required
          >
            {entries
              .filter((e) => !policy || e.organizationId === policy.organizationId)
              .map((e) => (
                <option key={e.id} value={e.id}>
                  {e.name} ({e.identifier})
                </option>
              ))}
          </Select>
        </Field>
        <div className="grid gap-4 sm:grid-cols-2">
          <Field label="Action" htmlFor="sp-action" required error={fieldError(save.error, "action")}>
            <Select id="sp-action" value={action} onChange={(e) => setAction(e.target.value as SoftwarePolicyAction)}>
              {ACTIONS.map((a) => (
                <option key={a.id} value={a.id}>
                  {a.label}
                </option>
              ))}
            </Select>
          </Field>
          <Field label="Applies to" htmlFor="sp-scope" required error={fieldError(save.error, "scope")}>
            <Select
              id="sp-scope"
              value={scope}
              onChange={(e) => {
                setScope(e.target.value as SoftwarePolicyScope);
                setSiteId("");
                setGroupId("");
              }}
            >
              <option value="org">The whole organization</option>
              <option value="site">One site</option>
              <option value="group">One device group</option>
            </Select>
          </Field>
        </div>
        {scope !== "org" && (
          <div className="grid gap-4 sm:grid-cols-2">
            <Field label="Site" htmlFor="sp-site" required error={fieldError(save.error, "siteId")}>
              <Select
                id="sp-site"
                value={siteId}
                onChange={(e) => {
                  setSiteId(e.target.value);
                  setGroupId("");
                }}
                required
              >
                <option value="">Choose…</option>
                {sites.items.map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.name}
                  </option>
                ))}
              </Select>
            </Field>
            {scope === "group" && (
              <Field label="Device group" htmlFor="sp-group" required error={fieldError(save.error, "groupId")}>
                <Select id="sp-group" value={groupId} onChange={(e) => setGroupId(e.target.value)} disabled={!siteId} required>
                  <option value="">Choose…</option>
                  {groups.items.map((g) => (
                    <option key={g.id} value={g.id}>
                      {g.name}
                    </option>
                  ))}
                </Select>
              </Field>
            )}
          </div>
        )}
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" className="size-4 accent-accent" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} />
          Enabled
        </label>
        {action === "install" && (
          <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" className="mt-0.5 size-4 shrink-0 accent-accent" checked={autoInstall} onChange={(e) => setAutoInstall(e.target.checked)} />
            <span>
              Install on check-in
              <span className="block text-xs text-muted">
                A computer of this scope that checks in without the package gets it. A failed install is not repeated at once. Sites and groups inherit it; add a policy for
                the same package at a site or group, with this off, to opt that site or group out.
              </span>
            </span>
          </label>
        )}
        <InlineError error={save.error} fields={["catalogEntryId", "action", "scope", "siteId", "groupId", "autoInstall"]} />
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
