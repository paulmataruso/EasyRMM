import { useState, type FormEvent } from "react";
import { Pencil, Play, Plus, ScrollText, Trash2 } from "lucide-react";
import { Link } from "react-router";
import { api, fieldError } from "../../api/client";
import { useApiMutation, useList } from "../../api/hooks";
import type { CatalogEntry, SoftwareApplyResult, SoftwarePolicy, SoftwarePolicyAction, SoftwarePolicyInput } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Badge, Button, buttonClasses, EmptyState, ErrorState, Field, IconButton, InlineError, Select, Spinner, TableWrap } from "../../components/ui";
import { formatDateTime, formatRelative, plural } from "../../lib/format";
import { CheckInInstalls } from "./CheckInInstalls";
import { ACTIONS, actionLabel, sourceLabel } from "./softwareCatalogText";

const PATHS = ["/software/policies", "/software/devices", "/jobs"];

function where(p: SoftwarePolicy): string {
  if (p.scope === "group") return `Group ${p.groupName} (${p.siteName})`;
  if (p.scope === "site") return `Site ${p.siteName}`;
  return "Whole organization";
}

/** The level whose page the policies are on: a new policy is made for it, and what is set above it is shown as inherited. */
export interface SoftwareScope {
  level: "organization" | "site" | "group";
  organizationId: string;
  siteId: string | null;
  groupId: string | null;
}

const APPLIES_TO: Record<SoftwareScope["level"], string> = {
  organization: "Applies to the whole organization.",
  site: "Applies to this site.",
  group: "Applies to this device group.",
};

/** Whether a policy concerns the level: what is set at it, above it (inherited) or, for a wider level, below it. */
function concerns(p: SoftwarePolicy, s: SoftwareScope): boolean {
  if (s.level === "organization" || p.scope === "org") return true;
  if (s.level === "site") return p.siteId === s.siteId;
  return p.scope === "site" ? p.siteId === s.siteId : p.groupId === s.groupId;
}

/** The page a policy set above this level is changed on, or null for one set at the level or below it. */
function inheritedFrom(p: SoftwarePolicy, s: SoftwareScope): string | null {
  if (p.scope === "org" && s.level !== "organization") return `/organizations/${s.organizationId}?tab=software`;
  if (p.scope === "site" && s.level === "group") return `/sites/${s.siteId}?tab=software`;
  return null;
}

/** A job's action as a policy action: a job uninstalls and upgrades where a policy removes and updates. */
function policyAction(jobAction: string): SoftwarePolicyAction {
  return jobAction === "uninstall" ? "remove" : jobAction === "upgrade" ? "update" : "install";
}

export function PoliciesTab({ scope }: { scope: SoftwareScope }) {
  const toast = useToast();
  const { organizationId } = scope;
  const list = useList<SoftwarePolicy>("/software/policies", { organizationId }, { keepPrevious: true });
  const entries = useList<CatalogEntry>("/software/catalog", { organizationId });
  const rows = list.items.filter((p) => concerns(p, scope));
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
      <CheckInInstalls scope={scope} />
      <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
        <p className="max-w-3xl text-sm text-muted">
          A policy installs, updates or removes a package from the{" "}
          <Link className="text-accent hover:underline" to={`/software?organizationId=${organizationId}`}>
            software catalog
          </Link>{" "}
          on the devices of this {scope.level === "group" ? "device group" : scope.level}. Applying one creates software jobs for the devices that need it;
          devices on another platform or without an agent are skipped.
        </p>
        {add}
      </div>
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : rows.length === 0 ? (
        <EmptyState title="No policies" icon={<ScrollText className="size-8" aria-hidden />}>
          {entries.items.length === 0 ? "Add a package to the catalog first." : "Choose a package and what to do with it."}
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
              {rows.map((p) => {
                const above = inheritedFrom(p, scope);
                return (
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
                    {above ? (
                      <div className="flex items-center justify-end gap-2 whitespace-nowrap">
                        <Badge tone="info">Inherited</Badge>
                        <Link className={buttonClasses("ghost", "sm")} to={above} aria-label={`Change ${p.entryName} ${actionLabel(p.action)} where it is set`}>
                          Change
                        </Link>
                      </div>
                    ) : (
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
                    )}
                  </td>
                </tr>
                );
              })}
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
      {editing && <PolicyDialog policy={editing === "new" ? null : editing} scope={scope} entries={entries.items} onClose={() => setEditing(null)} />}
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

function PolicyDialog({ policy, scope: here, entries, onClose }: { policy: SoftwarePolicy | null; scope: SoftwareScope; entries: CatalogEntry[]; onClose: () => void }) {
  const toast = useToast();
  const [catalogEntryId, setCatalogEntryId] = useState(policy?.catalogEntryId ?? entries[0]?.id ?? "");
  const [action, setAction] = useState<SoftwarePolicyAction>(policy?.action ?? "install");
  const [enabled, setEnabled] = useState(policy?.enabled ?? true);
  const [autoInstall, setAutoInstall] = useState(policy?.autoInstall ?? false);
  // Where the policy applies is the page it was made on, and never changes after.
  const target = policy ?? { scope: here.level === "organization" ? ("org" as const) : here.level, siteId: here.siteId, groupId: here.groupId };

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
    save.mutate({ catalogEntryId, scope: target.scope, siteId: target.siteId, groupId: target.groupId, action, enabled, autoInstall: action === "install" && autoInstall });
  }

  return (
    <Dialog open onClose={onClose} title={policy ? "Edit policy" : "New policy"} description={policy ? `Applies to: ${where(policy)}.` : APPLIES_TO[here.level]} size="lg">
      <form onSubmit={submit} className="flex flex-col gap-4">
        <Field label="Package" htmlFor="sp-entry" required error={fieldError(save.error, "catalogEntryId")}>
          <Select
            id="sp-entry"
            value={catalogEntryId}
            onChange={(e) => setCatalogEntryId(e.target.value)}
            required
          >
            {entries.map((e) => (
                <option key={e.id} value={e.id}>
                  {e.name} ({e.identifier})
                </option>
              ))}
          </Select>
        </Field>
        <Field label="Action" htmlFor="sp-action" required error={fieldError(save.error, "action")}>
          <Select id="sp-action" value={action} onChange={(e) => setAction(e.target.value as SoftwarePolicyAction)}>
            {ACTIONS.map((a) => (
              <option key={a.id} value={a.id}>
                {a.label}
              </option>
            ))}
          </Select>
        </Field>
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
        <InlineError error={save.error} fields={["catalogEntryId", "action", "autoInstall"]} />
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
