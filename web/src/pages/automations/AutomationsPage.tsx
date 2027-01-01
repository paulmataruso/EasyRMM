import { useState, type FormEvent } from "react";
import { Link, useNavigate } from "react-router";
import { History, Plus, Workflow as WorkflowIcon } from "lucide-react";
import { api, errorMessage } from "../../api/client";
import { useApiMutation, useList, useOrganizations } from "../../api/hooks";
import { useAuth } from "../../auth/AuthContext";
import { ScopeNote, UNKNOWN_SCOPE, useNodeScope } from "../../components/ScopeNote";
import { Dialog, ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, EmptyState, ErrorState, InlineError, SelectField, Spinner, TableWrap, TextField, TextareaField } from "../../components/ui";
import { PageHeader } from "../../components/ui";
import { formatRelative, plural } from "../../lib/format";
import type { Workflow } from "./model";

export function AutomationsPage() {
  const { can } = useAuth();
  const toast = useToast();
  // A workflow belongs to an organization, so a site, group or computer lists its organization's (ADR-0143 M6).
  const scope = useNodeScope();
  const workflows = useList<Workflow>(
    scope.status === "ok" ? "/automations" : null,
    scope.organizationId ? { organizationId: scope.organizationId } : undefined,
    { keepPrevious: true },
  );
  const below =
    scope.level === "site" ? `the site ${scope.siteName}` : scope.level === "group" ? `the group ${scope.groupName}` : scope.deviceName;
  const orgs = useOrganizations();
  const [creating, setCreating] = useState(false);
  const [deleting, setDeleting] = useState<Workflow | null>(null);

  const toggle = useApiMutation(({ w }: { w: Workflow }) => api.put<Workflow>(`/automations/${w.id}`, { enabled: !w.enabled }), {
    invalidate: ["/automations"],
    onSuccess: (w) => toast.success(w.enabled ? `Turned on ${w.name}.` : `Turned off ${w.name}.`),
  });
  const remove = useApiMutation((w: Workflow) => api.del(`/automations/${w.id}`), {
    invalidate: ["/automations"],
    onSuccess: () => {
      toast.success("Deleted the workflow and its history.");
      setDeleting(null);
    },
  });
  const orgName = (id: string) => orgs.items.find((o) => o.id === id)?.name ?? "";
  const canManageAny = can("automation.manage");

  return (
    <>
      <PageHeader
        title="Automations"
        subtitle="Workflows that run on their own: when an alert opens or a schedule comes due, check the device, then run a script, send an e-mail, tag it or move it."
        actions={
          canManageAny && (
            <Button variant="primary" icon={<Plus className="size-4" aria-hidden />} onClick={() => setCreating(true)}>
              New workflow
            </Button>
          )
        }
      />
      {scope.status === "ok" && scope.level !== "all" && (
        <ScopeNote>
          {scope.level === "organization"
            ? `Workflows of ${scope.organizationName}.`
            : `Workflows belong to an organization: these are all of ${scope.organizationName}'s, not only those that reach ${below}.`}
        </ScopeNote>
      )}
      {scope.status === "unknown" ? (
        <Alert tone="warn">{UNKNOWN_SCOPE}</Alert>
      ) : workflows.isPending ? (
        <Spinner />
      ) : workflows.isError ? (
        <ErrorState error={workflows.error} onRetry={() => void workflows.refetch()} />
      ) : workflows.items.length === 0 ? (
        <EmptyState
          title={scope.level === "all" ? "No workflows yet" : "No workflows here"}
          icon={<WorkflowIcon className="size-8" aria-hidden />}
          action={canManageAny && <Button onClick={() => setCreating(true)}>Build the first one</Button>}
        >
          A workflow joins the things EasyRMM already does, so that nobody has to do them by hand.
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th>Workflow</th>
                <th className="hidden md:table-cell">Organization</th>
                <th className="hidden sm:table-cell">Steps</th>
                <th className="hidden lg:table-cell">Changed</th>
                <th>State</th>
                <th>
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {workflows.items.map((w) => (
                <tr key={w.id}>
                  <td>
                    <Link to={`/automations/${w.id}`} className="font-medium text-fg hover:text-accent">
                      {w.name}
                    </Link>
                    <div className="text-xs text-muted md:hidden">{orgName(w.organizationId)}</div>
                    {w.description && <div className="max-w-md truncate text-xs text-muted">{w.description}</div>}
                  </td>
                  <td className="hidden md:table-cell">{orgName(w.organizationId)}</td>
                  <td className="hidden sm:table-cell">{plural(w.graph.nodes.length, "node")}</td>
                  <td className="hidden lg:table-cell">{formatRelative(w.updatedAt)}</td>
                  <td>
                    <Badge tone={w.enabled ? "ok" : "neutral"}>{w.enabled ? "On" : "Off"}</Badge>
                  </td>
                  <td>
                    <div className="flex flex-wrap justify-end gap-1.5">
                      <Link to={`/automations/${w.id}/history`} className="inline-flex items-center gap-1 rounded-md px-2 py-1 text-xs text-muted hover:bg-hover hover:text-fg">
                        <History className="size-3.5" aria-hidden />
                        History
                      </Link>
                      {w.canManage && (
                        <>
                          <Button
                            size="sm"
                            loading={toggle.isPending && toggle.variables?.w.id === w.id}
                            onClick={() => toggle.mutate({ w }, { onError: (e) => toast.error(errorMessage(e)) })}
                            aria-label={`${w.enabled ? "Turn off" : "Turn on"} ${w.name}`}
                          >
                            {w.enabled ? "Turn off" : "Turn on"}
                          </Button>
                          <Button size="sm" variant="danger-ghost" onClick={() => setDeleting(w)} aria-label={`Delete ${w.name}`}>
                            Delete
                          </Button>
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
      {creating && <CreateDialog defaultOrganizationId={scope.organizationId} onClose={() => setCreating(false)} />}
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && remove.mutate(deleting)}
        title={`Delete ${deleting?.name ?? "workflow"}?`}
        confirmLabel="Delete"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        This deletes the workflow and the history of everything it ran.
      </ConfirmDialog>
    </>
  );
}

function CreateDialog({ defaultOrganizationId, onClose }: { defaultOrganizationId: string; onClose: () => void }) {
  const navigate = useNavigate();
  const orgs = useOrganizations();
  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  // The organization chosen in the tree; with none, only an installation's one organization is unambiguous.
  const [organizationId, setOrganizationId] = useState(defaultOrganizationId);
  const chosen = organizationId || (orgs.items.length === 1 ? (orgs.items[0]?.id ?? "") : "");
  const create = useApiMutation(
    () => api.post<Workflow>("/automations", { organizationId: chosen, name, description, graph: { nodes: [], edges: [] }, enabled: false }),
    {
      invalidate: ["/automations"],
      onSuccess: (w) => {
        onClose();
        navigate(`/automations/${w.id}`);
      },
    },
  );
  function submit(e: FormEvent) {
    e.preventDefault();
    create.mutate();
  }
  return (
    <Dialog
      open
      onClose={onClose}
      title="New workflow"
      description="It starts empty and turned off. Build it on the canvas next."
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" type="submit" form="new-workflow" loading={create.isPending} disabled={!name.trim() || !chosen}>
            Create
          </Button>
        </>
      }
    >
      <form id="new-workflow" onSubmit={submit} className="flex flex-col gap-3">
        <SelectField label="Organization" required value={chosen} onChange={(e) => setOrganizationId(e.target.value)}>
          <option value="">Choose an organization</option>
          {orgs.items.map((o) => (
            <option key={o.id} value={o.id}>
              {o.name}
            </option>
          ))}
        </SelectField>
        <TextField label="Name" required maxLength={200} value={name} onChange={(e) => setName(e.target.value)} />
        <TextareaField label="Description" maxLength={2000} value={description} onChange={(e) => setDescription(e.target.value)} />
        {create.isError && <InlineError error={create.error} fields={["name", "organizationId", "description"]} />}
      </form>
    </Dialog>
  );
}
