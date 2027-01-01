import { useState } from "react";
import { Link } from "react-router";
import { FileDown, Pencil, Play, Plus, Trash2 } from "lucide-react";
import { api } from "../../api/client";
import { useApi, useApiMutation, useList, useOrganizations } from "../../api/hooks";
import type { OfficeDeployment, OfficeDeploymentDevice, OfficeInstallResult, OfficeOptions } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { ScopeNote, useNodeScope } from "../../components/ScopeNote";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, EmptyState, ErrorState, IconButton, InlineError, Spinner, TableWrap } from "../../components/ui";
import { formatRelative, plural } from "../../lib/format";
import { OfficeWizard, type OfficeDeploymentTarget } from "./OfficeWizard";
import { formatBytes } from "./softwareCatalogText";

const PATHS = ["/software/office/deployments", "/software/autoinstall", "/software/policies", "/software/devices"];

function where(d: OfficeDeployment): string {
  if (d.scope === "group") return `Group ${d.groupName} (${d.siteName})`;
  if (d.scope === "site") return `Site ${d.siteName}`;
  return "Whole organization";
}

/** What the server's copy of the files is doing, for a deployment that uses it. */
export function PayloadBadge({ d }: { d: OfficeDeployment }) {
  const p = d.payload;
  if (d.source !== "easyrmm") return <span className="text-muted">From Microsoft</span>;
  if (!p) return <span className="text-muted">From EasyRMM</span>;
  switch (p.state) {
    case "ready":
      return <Badge tone="ok">Files ready on the server{p.build ? ` (${p.build})` : ""}</Badge>;
    case "failed":
      return (
        <Badge tone="danger" title={p.error}>
          Download failed
        </Badge>
      );
    default:
      return (
        <Badge tone="info">
          {p.totalBytes > 0 ? `Downloading ${Math.floor((p.doneBytes * 100) / p.totalBytes)}% of ${formatBytes(p.totalBytes)}` : "Preparing the files"}
        </Badge>
      );
  }
}

/**
 * The Office deployments of the node chosen in the tree: the saved choice for a scope, the button that installs it,
 * and the switch that installs it on new computers when they check in. Below the organization it lists those that
 * cover the node (ADR-0143 M7): its own, its site's and the whole organization's.
 */
export function OfficeDeployments() {
  const scope = useNodeScope();
  const organizationId = scope.organizationId;
  const below = scope.level === "site" || scope.level === "group" || scope.level === "device";
  const toast = useToast();
  const orgs = useOrganizations();
  const options = useApi<OfficeOptions>("/software/office/options", undefined, { staleTime: 60_000 });
  const list = useList<OfficeDeployment>("/software/office/deployments", organizationId ? { organizationId } : undefined, {
    keepPrevious: true,
    // The server's copy of the files downloads in the background: follow it while it does.
    refetchInterval: (data) => (data?.items.some((d) => d.payload && (d.payload.state === "queued" || d.payload.state === "downloading")) ? 4000 : false),
  });
  const covering = list.items.filter((d) => {
    if (!below || d.scope === "org") return true;
    if (d.siteId !== scope.siteId) return false;
    return scope.level === "site" || d.scope === "site" || d.groupId === scope.groupId;
  });
  const [editing, setEditing] = useState<OfficeDeploymentTarget | null>(null);
  const [installing, setInstalling] = useState<OfficeDeployment | null>(null);
  const [deleting, setDeleting] = useState<OfficeDeployment | null>(null);

  const toggle = useApiMutation(
    (v: { d: OfficeDeployment; patch: { autoInstall?: boolean; enabled?: boolean } }) =>
      api.put<OfficeDeployment>(`/software/office/deployments/${v.d.id}`, {
        name: v.d.name,
        scope: v.d.scope,
        siteId: v.d.siteId,
        groupId: v.d.groupId,
        config: v.d.config,
        autoInstall: v.d.autoInstall,
        enabled: v.d.enabled,
        ...v.patch,
      }),
    { invalidate: PATHS },
  );
  const retry = useApiMutation((d: OfficeDeployment) => api.post<OfficeDeployment>(`/software/office/deployments/${d.id}/prepare`), { invalidate: PATHS });
  const remove = useApiMutation((d: OfficeDeployment) => api.del(`/software/office/deployments/${d.id}`), {
    invalidate: PATHS,
    onSuccess: () => {
      setDeleting(null);
      toast.success("Deleted the deployment. Office on computers stays.");
    },
  });
  const orgName = (id: string) => orgs.items.find((o) => o.id === id)?.name ?? "";
  const names = (d: OfficeDeployment) =>
    d.config.products.map((id) => options.data?.products.find((p) => p.id === id)?.name ?? id).join(", ");

  const add = (
    <Button variant="primary" icon={<Plus className="size-4" aria-hidden />} onClick={() => setEditing({ deployment: null, organizationId })} disabled={organizationId === ""} title={organizationId === "" ? "Choose an organization first" : undefined}>
      New deployment
    </Button>
  );
  return (
    <section className="mb-6" aria-labelledby="office-deployments">
      <div className="mb-2 flex flex-wrap items-center justify-between gap-2">
        <div>
          <h2 id="office-deployments" className="text-sm font-semibold">
            Deployments
          </h2>
          <p className="max-w-3xl text-sm text-muted">
            A deployment is Office for an organization, a site or a device group: the edition, apps, channel, languages and licence, and where the computers get the
            files. Install it by hand, or switch on installing it on new computers when they check in.
          </p>
        </div>
        {add}
      </div>
      {below && (
        <ScopeNote>
          {scope.level === "site" && `Deployments for the site ${scope.siteName}, its groups and the whole of ${scope.organizationName}.`}
          {scope.level === "group" && `Deployments that cover the group ${scope.groupName}: its own, those of the site ${scope.siteName} and of the whole of ${scope.organizationName}.`}
          {scope.level === "device" && `Deployments that cover ${scope.deviceName}: its group's, those of the site ${scope.siteName} and of the whole of ${scope.organizationName}.`}
        </ScopeNote>
      )}
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : covering.length === 0 ? (
        <EmptyState title="No Office deployments" icon={<FileDown className="size-8" aria-hidden />}>
          {organizationId === "" ? "Choose an organization in the tree to make one." : "Make a deployment to install Office on a scope, with no wizard each time."}
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th>Deployment</th>
                <th className="hidden md:table-cell">Where</th>
                <th className="hidden lg:table-cell">Files</th>
                <th>New computers</th>
                <th className="w-0">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {covering.map((d) => (
                <tr key={d.id}>
                  <td>
                    <div className="font-medium text-fg">
                      {d.name} {!d.enabled && <Badge>Off</Badge>}
                    </div>
                    <div className="text-xs text-muted">
                      {names(d)}
                      {organizationId === "" && orgName(d.organizationId) ? ` · ${orgName(d.organizationId)}` : ""}
                    </div>
                    <div className="text-xs text-muted">
                      {d.lastInstalledAt ? `Last installed ${formatRelative(d.lastInstalledAt)} on ${plural(d.lastInstalledDevices ?? 0, "computer")}` : "Not installed yet"}
                    </div>
                  </td>
                  <td className="hidden md:table-cell">{where(d)}</td>
                  <td className="hidden lg:table-cell">
                    <div className="flex flex-wrap items-center gap-2">
                      <PayloadBadge d={d} />
                      {d.payload?.state === "failed" && (
                        <Button onClick={() => retry.mutate(d)} loading={retry.isPending}>
                          Try again
                        </Button>
                      )}
                    </div>
                  </td>
                  <td>
                    <label className="flex items-center gap-1.5 text-xs text-muted">
                      <input
                        type="checkbox"
                        className="size-4 accent-accent"
                        checked={d.autoInstall}
                        disabled={toggle.isPending}
                        onChange={() => toggle.mutate({ d, patch: { autoInstall: !d.autoInstall } })}
                        aria-label={`Install ${d.name} on new computers`}
                      />
                      Install
                    </label>
                  </td>
                  <td>
                    <div className="flex items-center gap-1">
                      <IconButton label={`Install ${d.name} now`} disabled={!d.enabled || d.payload?.state === "failed"} onClick={() => setInstalling(d)}>
                        <Play className="size-4" aria-hidden />
                      </IconButton>
                      <IconButton label={`Edit ${d.name}`} onClick={() => setEditing({ deployment: d, organizationId: d.organizationId })}>
                        <Pencil className="size-4" aria-hidden />
                      </IconButton>
                      <IconButton label={`Delete ${d.name}`} onClick={() => setDeleting(d)}>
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
      {retry.isError && <InlineError error={retry.error} />}
      {editing && <OfficeWizard open onClose={() => setEditing(null)} deployment={editing} />}
      {installing && <InstallNowDialog deployment={installing} onClose={() => setInstalling(null)} />}
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && remove.mutate(deleting)}
        title="Delete deployment?"
        confirmLabel="Delete"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        {deleting?.name} will no longer be installed on new computers. Office already on computers stays.
      </ConfirmDialog>
    </section>
  );
}

/** Install now: every computer of the deployment's scope that lacks the Office it names, or the ones ticked. */
function InstallNowDialog({ deployment, onClose }: { deployment: OfficeDeployment; onClose: () => void }) {
  const toast = useToast();
  const devices = useList<OfficeDeploymentDevice>(`/software/office/deployments/${deployment.id}/devices`);
  const [chosen, setChosen] = useState<Set<string>>(new Set());
  const [result, setResult] = useState<OfficeInstallResult | null>(null);
  const install = useApiMutation((ids: string[]) => api.post<OfficeInstallResult>(`/software/office/deployments/${deployment.id}/install`, { deviceIds: ids }), {
    invalidate: PATHS.concat(["/jobs"]),
    onSuccess: (r) => {
      setResult(r);
      toast.success(r.devices === 0 ? "Nothing to install: every computer is up to date or waiting." : `Started the install on ${plural(r.devices, "computer")}.`);
    },
  });
  const pending = devices.items.filter((x) => x.status === "pending").length;
  const label = (x: OfficeDeploymentDevice) =>
    x.status === "compliant" ? "Has Office" : x.status === "blocked" ? "Blocked" : x.running ? "Installing" : x.attempts > 0 ? `Tried ${plural(x.attempts, "time")}` : "Needs Office";
  const tone = (x: OfficeDeploymentDevice) => (x.status === "compliant" ? "ok" : x.status === "blocked" ? "warn" : "neutral");
  return (
    <Dialog open onClose={onClose} size="lg" title={`Install ${deployment.name}`} description={`${where(deployment)}. Office installs with nobody watching; open apps are never closed.`}>
      <div className="flex flex-col gap-3 px-5 py-4">
        {deployment.source === "easyrmm" && deployment.payload?.state !== "ready" && (
          <Alert tone="info">The Office files are still coming to the server. The install starts once they are there; try again in a few minutes.</Alert>
        )}
        {devices.isPending ? (
          <Spinner />
        ) : devices.isError ? (
          <ErrorState error={devices.error} onRetry={() => void devices.refetch()} compact />
        ) : devices.items.length === 0 ? (
          <p className="text-sm text-muted">No Windows computers with an agent are in this scope.</p>
        ) : (
          <TableWrap>
            <table className="table-base">
              <thead>
                <tr>
                  <th className="w-0">
                    <span className="sr-only">Choose</span>
                  </th>
                  <th>Computer</th>
                  <th>Office</th>
                </tr>
              </thead>
              <tbody>
                {devices.items.map((x) => (
                  <tr key={x.deviceId}>
                    <td>
                      <input
                        type="checkbox"
                        className="size-4 accent-accent"
                        checked={chosen.has(x.deviceId)}
                        onChange={(e) => {
                          const next = new Set(chosen);
                          if (e.target.checked) next.add(x.deviceId);
                          else next.delete(x.deviceId);
                          setChosen(next);
                        }}
                        aria-label={`Choose ${x.name}`}
                      />
                    </td>
                    <td>{x.name}</td>
                    <td>
                      <Badge tone={tone(x)} title={x.note}>
                        {label(x)}
                      </Badge>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
        {result?.jobId && (
          <p className="text-sm text-muted" role="status">
            <Link className="text-accent hover:underline" to={`/jobs/${result.jobId}`}>
              Started on {plural(result.devices, "computer")}
            </Link>
            {result.compliant > 0 && `; ${plural(result.compliant, "computer")} already had it`}
            {result.blocked > 0 && `; ${plural(result.blocked, "computer")} left out (blocked)`}.
          </p>
        )}
        <InlineError error={install.error} />
        <div className="flex justify-end gap-2">
          <Button type="button" onClick={onClose}>
            Close
          </Button>
          <Button variant="primary" loading={install.isPending} disabled={devices.items.length === 0 || (chosen.size === 0 && pending === 0)} onClick={() => install.mutate([...chosen])}>
            {chosen.size > 0 ? `Install on ${plural(chosen.size, "chosen computer")}` : pending > 0 ? `Install on ${plural(pending, "computer")} that need it` : "Nothing to install"}
          </Button>
        </div>
      </div>
    </Dialog>
  );
}
