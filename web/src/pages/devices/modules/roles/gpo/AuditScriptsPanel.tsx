import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Badge, Button, InlineError, SelectField, TableWrap, TextField, TextareaField } from "../../../../../components/ui";
import { SkeletonTable } from "../../skeletons";
import { failureText } from "../../winmod";
import { EditChangeDialog } from "./EditChangeDialog";
import { AUDIT_LABEL, type AuditModel, type EditRequest, type ScriptKindModel, type ScriptRow, type ScriptsModel } from "./editing";
import { useEditModel } from "./SecurityPanel";
import type { Gpo } from "./types";

/** Advanced audit policy: the 60 subcategories, with what the GPO sets for each; changes are collected and saved as one. */
export function AuditPolicy({ device, gpo, canEdit }: { device: Device; gpo: Gpo; canEdit: boolean }) {
  const { read, model } = useEditModel<AuditModel>(device, gpo, "audit");
  const [pending, setPending] = useState<Record<string, number | null>>({});
  const [request, setRequest] = useState<EditRequest | null>(null);
  const m = model.data ?? null;
  const cats = Array.from(new Set((m?.items ?? []).map((i) => i.category)));
  const edits = Object.entries(pending);
  return (
    <div className="flex flex-col gap-3">
      <InlineError error={read.error ?? model.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!m && !read.data?.failure && !model.error && <SkeletonTable columns={2} rows={6} />}
      {m && (
        <>
          <p className="text-xs text-muted">
            Choose what each subcategory audits, then save. &quot;Not configured&quot; leaves the setting out of this GPO. For these to apply, the security option
            &quot;Audit: force audit policy subcategory settings to override category settings&quot; should be enabled.
          </p>
          {cats.map((c) => (
            <section key={c} aria-label={c}>
              <h4 className="mb-1 text-sm font-semibold">{c}</h4>
              <TableWrap><table className="table-base"><tbody>
                {m.items.filter((i) => i.category === c).map((i) => {
                  const v = i.guid in pending ? pending[i.guid] : i.value;
                  return (
                    <tr key={i.guid}>
                      <td className="w-1/2">{i.name} {i.guid in pending && <Badge tone="warn">changed</Badge>}</td>
                      <td>
                        <SelectField label={`${i.name} audits`} className="[&>span]:sr-only" value={v === null ? "n" : String(v)} disabled={!canEdit}
                          onChange={(e) => setPending({ ...pending, [i.guid]: e.target.value === "n" ? null : Number(e.target.value) })}>
                          <option value="n">Not configured</option>
                          {AUDIT_LABEL.map((l, n) => <option key={l} value={n}>{l}</option>)}
                        </SelectField>
                      </td>
                    </tr>
                  );
                })}
              </tbody></table></TableWrap>
            </section>
          ))}
          {canEdit && (
            <div className="flex gap-2">
              <Button variant="primary" disabled={edits.length === 0} onClick={() => setRequest({ gpoId: gpo.id, area: "audit", audit: edits.map(([guid, value]) => ({ guid, value })) })}>Review and save {edits.length > 0 ? `(${edits.length})` : ""}…</Button>
              <Button disabled={edits.length === 0} onClick={() => setPending({})}>Discard</Button>
            </div>
          )}
        </>
      )}
      {request && <EditChangeDialog device={device} gpo={gpo} request={request} title="Audit policy" onClose={() => { setRequest(null); setPending({}); }} />}
    </div>
  );
}

type Draft = Record<string, ScriptRow[]>;

function ScriptDialog({ row, kind, onSave, onClose }: { row: ScriptRow | null; kind: string; onSave: (r: ScriptRow) => void; onClose: () => void }) {
  const [cmd, setCmd] = useState(row?.cmd ?? "");
  const [params, setParams] = useState(row?.params ?? "");
  const [ps, setPs] = useState(row?.powershell ?? true);
  const [where, setWhere] = useState<"gpo" | "path">(row ? (row.inGpo ? "gpo" : "path") : "gpo");
  const [body, setBody] = useState(row?.body ?? "");
  const nameBad = !/^[A-Za-z0-9_. \\:$()-]{1,200}$/.test(cmd) || cmd.includes("..") || (where === "gpo" ? /[\\:]/.test(cmd) : !/[\\:]/.test(cmd));
  const bodyBad = where === "gpo" && (body.length === 0 || new TextEncoder().encode(body).length > 48 * 1024);
  return (
    <Dialog open onClose={onClose} title={row ? `Change ${row.cmd}` : `Add a ${kind.toLowerCase()} script`} size="lg"
      footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" disabled={nameBad || bodyBad || params.length > 500} onClick={() => onSave({ cmd, params, powershell: ps, inGpo: where === "gpo", body: where === "gpo" ? body : null })}>Add to the list</Button></>}>
      <div className="flex flex-col gap-3">
        <SelectField label="Kind of script" value={ps ? "ps" : "cmd"} onChange={(e) => setPs(e.target.value === "ps")}>
          <option value="ps">PowerShell script</option><option value="cmd">Batch file or program</option>
        </SelectField>
        <SelectField label="Where it is kept" value={where} onChange={(e) => setWhere(e.target.value as "gpo" | "path")} disabled={Boolean(row)}>
          <option value="gpo">In the GPO (EasyRMM stores the text)</option><option value="path">At a path or share the computers can reach</option>
        </SelectField>
        <TextField label={where === "gpo" ? "File name" : "Path"} value={cmd} onChange={(e) => setCmd(e.target.value)} disabled={Boolean(row)} placeholder={where === "gpo" ? "setup.ps1" : "\\\\server\\share\\setup.cmd"} error={cmd !== "" && nameBad ? (where === "gpo" ? "A file name, with no folder." : "A path or share, such as \\\\server\\share\\x.cmd.") : undefined} />
        <TextField label="Parameters" value={params} onChange={(e) => setParams(e.target.value)} />
        {where === "gpo" && <TextareaField label="Script text" rows={10} value={body} onChange={(e) => setBody(e.target.value)} className="font-mono text-xs" hint="At most 48 KiB. The whole text is shown for review before it is saved." />}
        <Alert tone="warn">A script runs with the rights of the computer (startup, shutdown) or the user (logon, logoff). Never put a password in one.</Alert>
      </div>
    </Dialog>
  );
}

/** Startup, shutdown, logon and logoff scripts: the lists as ordered rows with their parameters, the text of each script kept in the GPO. */
export function Scripts({ device, gpo, canEdit }: { device: Device; gpo: Gpo; canEdit: boolean }) {
  const { read, model } = useEditModel<ScriptsModel>(device, gpo, "scripts");
  const [draft, setDraft] = useState<Draft>({});
  const [dlg, setDlg] = useState<{ kind: string; index: number | null } | null>(null);
  const [request, setRequest] = useState<EditRequest | null>(null);
  const m = model.data ?? null;
  const rowsOf = (k: ScriptKindModel): ScriptRow[] => draft[k.kind] ?? k.entries;
  const changedKinds = Object.keys(draft);
  const set = (kind: string, rows: ScriptRow[]) => setDraft({ ...draft, [kind]: rows });
  function save() {
    if (!m) return;
    setRequest({
      gpoId: gpo.id, area: "scripts",
      scripts: changedKinds.map((kind) => ({
        kind,
        entries: (draft[kind] ?? []).map((r) => ({ cmd: r.cmd, params: r.params, powershell: r.powershell, ...(r.inGpo && r.body !== null ? { body: r.body } : {}) })),
      })),
    });
  }
  return (
    <div className="flex flex-col gap-4">
      <InlineError error={read.error ?? model.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!m && !read.data?.failure && !model.error && <SkeletonTable columns={3} rows={4} />}
      {m && m.kinds.map((k) => (
        <section key={k.kind} aria-label={`${k.kind} scripts`}>
          <div className="mb-1 flex items-center justify-between">
            <h4 className="text-sm font-semibold">{k.kind} scripts <span className="text-xs font-normal text-muted">({k.side === "Machine" ? "computer" : "user"})</span> {k.kind in draft && <Badge tone="warn">changed</Badge>}</h4>
            {canEdit && <Button size="sm" onClick={() => setDlg({ kind: k.kind, index: null })}>Add…</Button>}
          </div>
          {rowsOf(k).length === 0 ? <p className="text-sm text-muted">None.</p> : (
            <TableWrap><table className="table-base"><tbody>
              {rowsOf(k).map((r, i) => (
                <tr key={`${r.cmd}-${i}`}>
                  <td className="w-8 text-muted">{i + 1}</td>
                  <td><span className="font-medium break-all">{r.cmd}</span> <Badge>{r.powershell ? "PowerShell" : "batch"}</Badge> {!r.inGpo && <Badge tone="info">at a path</Badge>}<div className="break-all text-xs text-muted">{r.params}</div></td>
                  <td className="whitespace-nowrap text-right">
                    {canEdit && (
                      <>
                        <Button size="sm" variant="ghost" disabled={i === 0} onClick={() => { const a = [...rowsOf(k)]; [a[i - 1], a[i]] = [a[i]!, a[i - 1]!]; set(k.kind, a); }}>Up</Button>
                        <Button size="sm" variant="ghost" disabled={i === rowsOf(k).length - 1} onClick={() => { const a = [...rowsOf(k)]; [a[i + 1], a[i]] = [a[i]!, a[i + 1]!]; set(k.kind, a); }}>Down</Button>
                        {r.inGpo && <Button size="sm" variant="ghost" onClick={() => setDlg({ kind: k.kind, index: i })}>Edit</Button>}
                        <Button size="sm" variant="danger-ghost" onClick={() => set(k.kind, rowsOf(k).filter((_, j) => j !== i))}>Remove</Button>
                      </>
                    )}
                  </td>
                </tr>
              ))}
            </tbody></table></TableWrap>
          )}
        </section>
      ))}
      {m && canEdit && (
        <div className="flex gap-2">
          <Button variant="primary" disabled={changedKinds.length === 0} onClick={save}>Review and save…</Button>
          <Button disabled={changedKinds.length === 0} onClick={() => setDraft({})}>Discard</Button>
        </div>
      )}
      {dlg && m && (
        <ScriptDialog
          kind={dlg.kind}
          row={dlg.index === null ? null : (rowsOf(m.kinds.find((k) => k.kind === dlg.kind)!)[dlg.index] ?? null)}
          onClose={() => setDlg(null)}
          onSave={(row) => {
            const k = m.kinds.find((x) => x.kind === dlg.kind)!;
            const rows = [...rowsOf(k)];
            if (dlg.index === null) rows.push(row);
            else rows[dlg.index] = row;
            set(dlg.kind, rows);
            setDlg(null);
          }}
        />
      )}
      {request && <EditChangeDialog device={device} gpo={gpo} request={request} title="Scripts" onClose={() => { setRequest(null); setDraft({}); }} />}
    </div>
  );
}
