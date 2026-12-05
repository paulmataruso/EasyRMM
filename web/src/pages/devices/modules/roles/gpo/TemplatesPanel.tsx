import { useEffect, useMemo, useRef, useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { useApi } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { Alert, Badge, Button, Card, EmptyState, InlineError, Segmented, TableWrap, TextField } from "../../../../../components/ui";
import { UsageMeter } from "../../../../../components/Meter";
import { RowMenu } from "../../../../../nav/RowMenu";
import { Copy, Pencil } from "lucide-react";
import { ResizableNav, TreeNav } from "../../../../../components/TreeNav";
import { SkeletonTable } from "../../skeletons";
import { failureText, useWinmodRead } from "../../winmod";
import { PolicyEditor } from "./PolicyEditor";
import { RegistryRemoveDialog, RegistrySetDialog } from "./RegistryDialogs";
import { MODULE } from "./gpoText";
import { categoryItems, policyItems, STATE_LABEL, type AdmxStatus, type ExtraRow, type PolicyList, type Scope, type TreeNode } from "./admx";
import { syncTemplates, type SyncProgress } from "./templateSync";
import type { Gpo } from "./types";

interface PolRead {
  gpoId: string;
}

/**
 * Administrative templates (ADR-0083 section 3): the controller's own template files, copied to the server in pieces, show every
 * setting as the Group Policy Management Editor does, searchable by name, explanation or registry path, with the state it has in
 * this GPO. Third-party templates in the central store appear after the next load, with no release of ours. Settings no template
 * describes are listed apart, and edited by their registry key.
 */
export function TemplatesPanel({ device, gpo, writable, canEdit, local = false }: { device: Device; gpo: Gpo; writable: boolean; canEdit: boolean; local?: boolean }) {
  const client = useQueryClient();
  const status = useApi<AdmxStatus>(`/devices/${device.id}/gpo/admx/status`);
  const [lang] = useState("en-US");
  const [progress, setProgress] = useState<SyncProgress | null>(null);
  const [syncError, setSyncError] = useState<string | null>(null);
  const abort = useRef<AbortController | null>(null);
  useEffect(() => () => abort.current?.abort(), []);
  const st = status.data ?? null;

  async function load() {
    abort.current?.abort();
    const ctl = new AbortController();
    abort.current = ctl;
    setSyncError(null);
    setProgress({ step: "listing", done: 0, total: 0 });
    try {
      await syncTemplates(device.id, lang, setProgress, ctl.signal);
      void client.invalidateQueries({ predicate: (q) => String(q.queryKey[0]).includes("/gpo/admx") });
      void status.refetch();
    } catch (err) {
      if (!(err instanceof DOMException && err.name === "AbortError")) setSyncError(err instanceof Error ? err.message : "The templates could not be loaded.");
    } finally {
      setProgress(null);
    }
  }

  const loading = progress !== null;
  const pct = progress && progress.total > 0 ? (progress.done / progress.total) * 100 : 0;
  return (
    <Card
      title={local ? "Administrative templates of this computer" : "Administrative templates"}
      actions={
        <Button size="sm" onClick={() => void load()} disabled={loading}>
          {st?.ready ? "Load again" : "Load the templates"}
        </Button>
      }
    >
      <div className="flex flex-col gap-3">
        <InlineError error={status.error} />
        {syncError && <Alert tone="warn">{syncError}</Alert>}
        {loading && (
          <UsageMeter
            label={progress.step === "listing" ? "Listing the controller's template files" : "Copying template files"}
            percent={pct}
            detail={`${progress.done} of ${progress.total} files`}
          />
        )}
        {!st ? (
          <SkeletonTable columns={3} rows={3} />
        ) : !st.ready && !loading ? (
          <EmptyState compact title="The templates are not loaded yet">
            The settings come from the controller&apos;s own template files ({st.listed > 0 ? `${st.stored} of ${st.listed} copied` : "none copied"}). Loading copies them to this server in
            pieces; it takes a few minutes the first time and only what changed after that. The controller&apos;s files are only read.
          </EmptyState>
        ) : st.ready ? (
          <Browser device={device} gpo={gpo} st={st} writable={writable} canEdit={canEdit} local={local} />
        ) : null}
      </div>
    </Card>
  );
}

function Browser({ device, gpo, st, writable, canEdit, local }: { device: Device; gpo: Gpo; st: AdmxStatus; writable: boolean; canEdit: boolean; local: boolean }) {
  // A computer's own policy is read from its local policy files; a GPO's from a backup of it.
  const pol = useWinmodRead<PolRead>(device.id, local ? `${MODULE}.local_pol_read` : `${MODULE}.pol_read`, local ? {} : { id: gpo.id });
  const at = pol.data?.finishedAt ?? "";
  const tree = useApi<TreeNode[]>(`/devices/${device.id}/gpo/admx/tree`, { h: st.hash });
  const [q, setQ] = useState("");
  const [category, setCategory] = useState("");
  const [scope, setScope] = useState<Scope>("computer");
  const [configured, setConfigured] = useState(false);
  const [offset, setOffset] = useState(0);
  const [open, setOpen] = useState<string | null>(null);
  const [rowMenu, setRowMenu] = useState<{ anchor: HTMLElement; id: string; name: string; category: string } | null>(null);
  const [extraOpen, setExtraOpen] = useState(false);
  const havePol = Boolean(pol.data?.data);
  const list = useApi<PolicyList>(
    `/devices/${device.id}/gpo/admx/policies`,
    { q: q.trim(), category, class: scope === "computer" ? "Machine" : "User", gpoId: gpo.id, scope, configured: configured && havePol ? "1" : "", offset, limit: 40, at, h: st.hash },
    { keepPrevious: true },
  );
  const navItems = useMemo(() => categoryItems(tree.data), [tree.data]);
  const page = list.data ?? null;
  const rows = policyItems(page);
  return (
    <div className="flex flex-col gap-3">
      <p className="text-xs text-muted">
        {st.total} template files from {st.source === "central store" ? "the domain's central store" : "the controller's own folder"}, language {st.lang}.
        {havePol ? "" : " Reading this GPO's registry policy so each setting shows its state…"}
      </p>
      {pol.data?.failure && <Alert tone="warn">{failureText(pol.data.failure)}</Alert>}
      <div className="grid grid-cols-1 items-end gap-3 md:grid-cols-[1fr_auto_auto]">
        <TextField label="Find a setting" value={q} onChange={(e) => { setQ(e.target.value); setOffset(0); }} placeholder="A name, a word from its explanation or a registry path" />
        <Segmented
          label="Configuration"
          value={scope}
          onChange={(v) => { setScope(v); setOffset(0); }}
          options={[{ value: "computer", label: "Computer" }, { value: "user", label: "User" }]}
        />
        <label className="flex items-center gap-2 pb-2 text-sm">
          <input type="checkbox" checked={configured} disabled={!havePol} onChange={(e) => { setConfigured(e.target.checked); setOffset(0); }} /> Configured only
        </label>
      </div>
      <ResizableNav
        title="Categories"
        storeKey="easyrmm.admx.nav"
        aside={<TreeNav label="Template categories" allLabel="All settings" items={navItems} loading={tree.isPending} active={category} onChange={(id) => { setCategory(id); setOffset(0); }} />}
      >
        <div className="min-w-0">
          <InlineError error={tree.error} />
          <InlineError error={list.error} />
          {!page ? (
            <SkeletonTable columns={3} rows={6} />
          ) : rows.length === 0 ? (
            <EmptyState compact title="No settings match">Try another word, another category, or turn off Configured only.</EmptyState>
          ) : (
            <TableWrap>
              <table className="table-base">
                <thead><tr><th scope="col">Setting</th><th scope="col">State</th><th scope="col" className="hidden md:table-cell">Category</th></tr></thead>
                <tbody>
                  {rows.map((p) => (
                    <tr key={p.id} aria-haspopup="menu" onContextMenu={(e) => { e.preventDefault(); setRowMenu({ anchor: e.currentTarget, id: p.id, name: p.display || p.id, category: p.category }); }}>
                      <td><Button variant="ghost" size="sm" className="h-auto whitespace-normal py-1 text-left font-medium text-accent" onClick={() => setOpen(p.id)}
                        onKeyDown={(e) => { if (e.key === "ContextMenu" || (e.key === "F10" && e.shiftKey)) { e.preventDefault(); setRowMenu({ anchor: e.currentTarget, id: p.id, name: p.display || p.id, category: p.category }); } }}>{p.display || p.id}</Button></td>
                      <td>{p.state ? <Badge tone={p.state === "notConfigured" ? "neutral" : p.state === "enabled" ? "ok" : "warn"}>{STATE_LABEL[p.state]}</Badge> : "—"}</td>
                      <td className="hidden break-words text-xs text-muted md:table-cell">{p.category}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
          )}
          {page && page.total > 0 && (
            <div className="flex items-center justify-between pt-2 text-xs text-muted">
              <span>{`${offset + 1} to ${offset + rows.length} of ${page.total}`}</span>
              <span className="flex gap-2">
                <Button size="sm" variant="ghost" disabled={offset === 0} onClick={() => setOffset(Math.max(0, offset - 40))}>Previous</Button>
                <Button size="sm" variant="ghost" disabled={offset + 40 >= page.total} onClick={() => setOffset(offset + 40)}>Next</Button>
              </span>
            </div>
          )}
        </div>
      </ResizableNav>
      <div>
        <Button size="sm" variant="ghost" onClick={() => setExtraOpen(!extraOpen)} disabled={!havePol || local} hidden={local}>
          {extraOpen ? "Hide" : "Show"} extra registry settings (no template describes them)
        </Button>
        {extraOpen && havePol && <ExtraSettings device={device} gpo={gpo} scope={scope} at={at} can={canEdit && writable} />}
      </div>
      {!canEdit && <p className="text-xs text-muted">{local ? "Changing this computer's own policy needs the Group Policy edit permission, on a computer that is not joined to a domain." : "Changes need the Group Policy edit permission."}</p>}
      {rowMenu && (
        <RowMenu
          anchor={rowMenu.anchor}
          label={rowMenu.name}
          onClose={() => setRowMenu(null)}
          items={[
            { key: "edit", label: "Edit setting", icon: <Pencil className="size-4" aria-hidden />, onSelect: () => setOpen(rowMenu.id) },
            { key: "copy", label: "Copy category path", icon: <Copy className="size-4" aria-hidden />, onSelect: () => void navigator.clipboard?.writeText(rowMenu.category) },
          ]}
        />
      )}
      {open && <PolicyEditor device={device} gpo={gpo} policyId={open} defaultScope={scope} canEdit={canEdit && writable} local={local} onClose={() => setOpen(null)} />}
    </div>
  );
}

function ExtraSettings({ device, gpo, scope, at, can }: { device: Device; gpo: Gpo; scope: Scope; at: string; can: boolean }) {
  const read = useApi<ExtraRow[]>(`/devices/${device.id}/gpo/admx/extra`, { gpoId: gpo.id, scope, at });
  const [edit, setEdit] = useState<{ row: ExtraRow; remove: boolean } | null>(null);
  const rows = read.data ?? null;
  return (
    <div className="mt-2">
      <InlineError error={read.error} />
      {!rows ? <SkeletonTable columns={4} rows={3} /> : rows.length === 0 ? (
        <p className="text-sm text-muted">Every registry value in this GPO is described by a template.</p>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead><tr><th scope="col">Key</th><th scope="col">Name</th><th scope="col">Type</th><th scope="col">Value</th><th scope="col"><span className="sr-only">Actions</span></th></tr></thead>
            <tbody>
              {rows.map((r) => (
                <tr key={`${r.key}\\${r.valueName}`}>
                  <td className="break-all text-xs">{r.key}</td>
                  <td className="font-medium">{r.valueName}</td>
                  <td>{r.type}</td>
                  <td className="break-all">{r.value}</td>
                  <td className="whitespace-nowrap text-right">
                    {can && !r.valueName.startsWith("**") && (
                      <>
                        <Button size="sm" variant="ghost" onClick={() => setEdit({ row: r, remove: false })}>Change</Button>
                        <Button size="sm" variant="danger-ghost" onClick={() => setEdit({ row: r, remove: true })}>Not configured</Button>
                      </>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {edit && !edit.remove && (
        <RegistrySetDialog device={device} gpo={gpo} mode="policy" scope={scope} entry={{ key: `${scope === "computer" ? "HKLM" : "HKCU"}\\${edit.row.key}`, name: edit.row.valueName, type: edit.row.type, value: edit.row.value, state: "Set" }} defaultKey="" onClose={() => setEdit(null)} />
      )}
      {edit && edit.remove && (
        <RegistryRemoveDialog device={device} gpo={gpo} mode="policy" scope={scope} entry={{ key: `${scope === "computer" ? "HKLM" : "HKCU"}\\${edit.row.key}`, name: edit.row.valueName, type: edit.row.type, value: edit.row.value, state: "Set" }} onClose={() => setEdit(null)} />
      )}
    </div>
  );
}

