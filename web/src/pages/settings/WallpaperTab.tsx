// Settings > Session wallpaper (ADR-0142): the designs, and which one each organization's computers show during a remote
// session.

import { useState, type FormEvent } from "react";
import { Link, useNavigate } from "react-router";
import { api, errorMessage, fieldError } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { DesignSummary, DesignView, WallpaperOrganization, WallpaperOverview } from "../../api/wallpaperTypes";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, buttonClasses, Card, ErrorState, InlineError, Select, SettingsStack, Spinner, TableWrap, TextField } from "../../components/ui";
import { BUILTIN } from "./wallpaper/layout";

export const WALLPAPER = "/wallpaper";

export const designPath = (id: string) => `/settings/session-wallpaper/designs/${id}`;

export function WallpaperTab() {
  const q = useApi<WallpaperOverview>(WALLPAPER);
  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  return (
    <SettingsStack>
      {q.data.canEdit && <Designs designs={q.data.designs} />}
      <Organizations data={q.data} />
    </SettingsStack>
  );
}

function Designs({ designs }: { designs: DesignSummary[] }) {
  const toast = useToast();
  const [copy, setCopy] = useState<DesignSummary | null>(null);
  const [removing, setRemoving] = useState<DesignSummary | null>(null);
  const remove = useApiMutation((d: DesignSummary) => api.del(`${WALLPAPER}/designs/${d.id}`), {
    invalidate: [WALLPAPER, "/audit"],
    onSuccess: (_, d) => {
      setRemoving(null);
      toast.success(`${d.name} deleted.`);
    },
  });
  const builtin = designs.find((d) => d.id === BUILTIN);
  return (
    <Card
      title="Designs"
      padded={false}
      actions={
        builtin && (
          <Button variant="primary" size="sm" onClick={() => setCopy(builtin)}>
            New design
          </Button>
        )
      }
    >
      <ul className="divide-y divide-line">
        {designs.map((d) => (
          <li key={d.id} className="flex flex-wrap items-center justify-between gap-3 px-4 py-2.5">
            <span className="min-w-0 truncate text-sm font-medium">{d.name}</span>
            <span className="flex gap-2">
              <Link to={designPath(d.id)} className={buttonClasses("secondary", "sm")} aria-label={`${d.id === BUILTIN ? "View" : "Edit"} ${d.name}`}>
                {d.id === BUILTIN ? "View" : "Edit"}
              </Link>
              <Button size="sm" aria-label={`Duplicate ${d.name}`} onClick={() => setCopy(d)}>
                Duplicate
              </Button>
              {d.id !== BUILTIN && (
                <Button size="sm" variant="danger-ghost" aria-label={`Delete ${d.name}`} onClick={() => setRemoving(d)}>
                  Delete
                </Button>
              )}
            </span>
          </li>
        ))}
      </ul>
      {copy && <CopyDialog source={copy} onClose={() => setCopy(null)} />}
      <ConfirmDialog
        open={removing !== null}
        onClose={() => {
          setRemoving(null);
          remove.reset();
        }}
        onConfirm={() => removing && remove.mutate(removing)}
        title={`Delete ${removing?.name ?? "design"}`}
        confirmLabel="Delete"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        <p>Organizations that use it go back to the default. Its pictures are deleted with it.</p>
      </ConfirmDialog>
    </Card>
  );
}

/** Makes a design as a copy of another and opens it in the editor. */
export function CopyDialog({ source, onClose }: { source: DesignSummary; onClose: () => void }) {
  const navigate = useNavigate();
  const [name, setName] = useState(source.id === BUILTIN ? "" : `${source.name} copy`);
  const create = useApiMutation(() => api.post<DesignView>(`${WALLPAPER}/designs`, { name, copyOf: source.id }), {
    invalidate: [WALLPAPER, "/audit"],
    onSuccess: (d) => {
      onClose();
      void navigate(designPath(d.id));
    },
  });
  const submit = (e: FormEvent) => {
    e.preventDefault();
    create.mutate(undefined);
  };
  return (
    <Dialog open onClose={onClose} title={source.id === BUILTIN ? "New design" : `Duplicate ${source.name}`} description="It starts as a copy that you then change.">
      <form onSubmit={submit} className="space-y-3">
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={100} required autoFocus error={fieldError(create.error, "name")} />
        <InlineError error={create.error} fields={["name"]} />
        <div className="flex justify-end gap-2">
          <Button onClick={onClose}>Cancel</Button>
          <Button type="submit" variant="primary" loading={create.isPending} disabled={name.trim() === ""}>
            Create
          </Button>
        </div>
      </form>
    </Dialog>
  );
}

function Organizations({ data }: { data: WallpaperOverview }) {
  const toast = useToast();
  const nameOf = (id: string) => data.designs.find((d) => d.id === id)?.name ?? "";
  const failed = (e: unknown) => toast.error(errorMessage(e));
  const setDefault = useApiMutation((design: string) => api.put(`${WALLPAPER}/default`, { design }), {
    invalidate: [WALLPAPER, "/audit"],
    onSuccess: () => toast.success("Default design saved."),
  });
  const assign = useApiMutation(
    ({ org, ...change }: { org: WallpaperOrganization; design?: string; show?: boolean }) => api.put(`${WALLPAPER}/organizations/${org.id}`, change),
    { invalidate: [WALLPAPER, "/organizations", "/audit"], onSuccess: (_, v) => toast.success(`${v.org.name} saved.`) },
  );
  return (
    <Card title="Organizations" padded={false}>
      <div className="flex flex-wrap items-center gap-2 border-b border-line px-4 py-3 text-sm">
        <label htmlFor="wallpaper-default">Organizations without a design of their own use</label>
        <Select id="wallpaper-default" className="w-auto" value={data.default} disabled={!data.canEdit || setDefault.isPending} onChange={(e) => setDefault.mutate(e.target.value, { onError: failed })}>
          {data.designs.map((d) => (
            <option key={d.id} value={d.id}>
              {d.name}
            </option>
          ))}
        </Select>
      </div>
      <TableWrap className="rounded-none border-0">
        <table className="w-full text-sm">
          <thead>
            <tr className="border-b border-line text-left text-xs text-muted">
              <th className="px-4 py-2 font-medium">Organization</th>
              <th className="px-4 py-2 font-medium">Design</th>
              <th className="px-4 py-2 font-medium">Show on remote sessions</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-line">
            {data.organizations.map((o) => (
              <tr key={o.id}>
                <td className="px-4 py-2">
                  <Link to={`/organizations/${o.id}`} className="text-accent hover:underline">
                    {o.name}
                  </Link>
                </td>
                <td className="px-4 py-2">
                  <Select aria-label={`Design for ${o.name}`} className="w-auto" value={o.design} onChange={(e) => assign.mutate({ org: o, design: e.target.value }, { onError: failed })}>
                    <option value="default">Default ({nameOf(data.default)})</option>
                    {data.designs.map((d) => (
                      <option key={d.id} value={d.id}>
                        {d.name}
                      </option>
                    ))}
                  </Select>
                </td>
                <td className="px-4 py-2">
                  <input type="checkbox" className="size-4 accent-accent" aria-label={`Show on remote sessions for ${o.name}`} checked={o.show} onChange={(e) => assign.mutate({ org: o, show: e.target.checked }, { onError: failed })} />
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </TableWrap>
    </Card>
  );
}
