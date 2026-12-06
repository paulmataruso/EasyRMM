import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Badge, Button, EmptyState, InlineError, SelectField, TableWrap, TextField } from "../../../../../components/ui";
import { SkeletonTable } from "../../skeletons";
import { NewButton } from "./NewButton";
import { failureText } from "../../winmod";
import { EditChangeDialog } from "./EditChangeDialog";
import type { EditRequest, Versions } from "./editing";
import { useEditModel } from "./SecurityPanel";
import { NESTED_STARTS, NestedEditor, xmlError, type Xml } from "./NestedXml";
import type { Gpo } from "./types";

interface Attr { name: string; value: string }
export interface Filter { kind: string; bool: string; not: boolean; attrs: Attr[]; children?: Filter[] }
export interface PrefItem {
  uid: string; name: string; kind: string; action: string; disabled: boolean; props: Attr[]; filters: Filter[]; secret: boolean; collection: string; nested?: Xml[];
}
interface PrefFile { file: string; side: string; group: string; items: PrefItem[] }
interface PrefKind { key: string; label: string; dir: string; file: string; items: { name: string; clsid: string }[] }
interface PrefModel { versions: Versions; files: PrefFile[]; kinds?: PrefKind[] }

const ACTION: Record<string, string> = { C: "Create", R: "Replace", U: "Update", D: "Delete" };
/** The filter kinds the console offers (MS-GPPREF), with the attributes each starts from. */
export const FILTER_KINDS: Record<string, string[]> = {
  FilterGroup: ["name", "sid", "userContext", "primaryGroup", "localGroup"],
  FilterComputer: ["type", "name"],
  FilterUser: ["name", "sid"],
  FilterOrgUnit: ["name", "userContext", "directMember"],
  FilterIpRange: ["min", "max"],
  FilterSite: ["name"],
  FilterOs: ["class", "version", "edition", "sp"],
  FilterDomain: ["name", "userContext"],
  FilterLdap: ["searchFilter", "binding", "attribute", "variableName"],
  FilterRegistry: ["type", "hive", "key", "valueName", "valueType", "valueData"],
  FilterFile: ["path", "type"],
  FilterWmi: ["query", "namespace", "property", "variableName"],
  FilterCollection: [],
};

const ATTR_NAME = /^[A-Za-z][A-Za-z0-9_]{0,40}$/;
const attrError = (a: Attr[]): string | undefined => {
  for (const x of a) {
    if (!ATTR_NAME.test(x.name)) return `"${x.name}" is not an attribute name.`;
    if (/password/i.test(x.name)) return "EasyRMM does not write a password into a preference.";
    if (x.value.length > 2048 || /[\r\n]/.test(x.value)) return `The value of ${x.name} is too long or has a line break.`;
  }
  return new Set(a.map((x) => x.name)).size !== a.length ? "An attribute is given twice." : undefined;
};

function AttrRows({ attrs, onChange, label }: { attrs: Attr[]; onChange: (a: Attr[]) => void; label: string }) {
  return (
    <div className="flex flex-col gap-1">
      {attrs.map((a, i) => (
        <div key={i} className="grid grid-cols-[10rem_1fr_auto] gap-2">
          <TextField label={`${label} name ${i + 1}`} className="[&>span]:sr-only" value={a.name} onChange={(e) => onChange(attrs.map((x, j) => (j === i ? { ...x, name: e.target.value } : x)))} />
          <TextField label={`${label} value ${i + 1}`} className="[&>span]:sr-only" value={a.value} onChange={(e) => onChange(attrs.map((x, j) => (j === i ? { ...x, value: e.target.value } : x)))} />
          <Button size="sm" variant="ghost" onClick={() => onChange(attrs.filter((_, j) => j !== i))}>Remove</Button>
        </div>
      ))}
      <div><Button size="sm" variant="ghost" onClick={() => onChange([...attrs, { name: "", value: "" }])}>Add {label.toLowerCase()}…</Button></div>
    </div>
  );
}

function FilterEditor({ filters, onChange }: { filters: Filter[]; onChange: (f: Filter[]) => void }) {
  return (
    <div className="flex flex-col gap-2">
      {filters.map((f, i) => (
        <div key={i} className="rounded border border-line p-2">
          <div className="mb-1 flex flex-wrap items-center gap-2">
            {i > 0 && (
              <select aria-label={`Filter ${i + 1} joins with`} value={f.bool || "AND"} onChange={(e) => onChange(filters.map((x, j) => (j === i ? { ...x, bool: e.target.value } : x)))}>
                <option>AND</option><option>OR</option>
              </select>
            )}
            <label className="flex items-center gap-1 text-sm"><input type="checkbox" checked={f.not} onChange={(e) => onChange(filters.map((x, j) => (j === i ? { ...x, not: e.target.checked } : x)))} /> NOT</label>
            <strong className="text-sm">{f.kind.replace(/^Filter/, "")}</strong>
            <Button size="sm" variant="danger-ghost" onClick={() => onChange(filters.filter((_, j) => j !== i))}>Remove filter</Button>
          </div>
          <AttrRows label="Attribute" attrs={f.attrs} onChange={(a) => onChange(filters.map((x, j) => (j === i ? { ...x, attrs: a } : x)))} />
          {f.kind === "FilterCollection" && <div className="ml-4 mt-2"><FilterEditor filters={f.children ?? []} onChange={(c) => onChange(filters.map((x, j) => (j === i ? { ...x, children: c } : x)))} /></div>}
        </div>
      ))}
      <div className="flex items-center gap-2">
        <select aria-label="Add a filter" value="" onChange={(e) => e.target.value && onChange([...filters, { kind: e.target.value, bool: "AND", not: false, attrs: FILTER_KINDS[e.target.value]!.map((name) => ({ name, value: "" })), children: [] }])}>
          <option value="">Add a filter…</option>
          {Object.keys(FILTER_KINDS).map((k) => <option key={k} value={k}>{k.replace(/^Filter/, "")}</option>)}
        </select>
      </div>
    </div>
  );
}

const clean = (fs: Filter[]): Filter[] => fs.map((f) => ({ ...f, attrs: f.attrs.filter((a) => a.value !== "" || !(FILTER_KINDS[f.kind] ?? []).includes(a.name)), children: f.children ? clean(f.children) : undefined }));
const filterError = (fs: Filter[], depth = 0): string | undefined => {
  if (depth > 4) return "Filters are nested at most four deep.";
  for (const f of fs) {
    const e = attrError(f.attrs) ?? filterError(f.children ?? [], depth + 1);
    if (e) return e;
  }
  return undefined;
};

function ItemDialog({ file, item, device, gpo, onClose }: { file: string; item: PrefItem; device: Device; gpo: Gpo; onClose: () => void }) {
  const [name, setName] = useState(item.name);
  const [props, setProps] = useState<Attr[]>(item.props);
  const [filters, setFilters] = useState<Filter[]>(item.filters);
  const [nested, setNested] = useState<Xml[]>(item.nested ?? []);
  const hasNested = (item.nested?.length ?? 0) > 0 || Boolean(NESTED_STARTS[item.kind]);
  const [request, setRequest] = useState<EditRequest | null>(null);
  const err = attrError(props) ?? filterError(filters) ?? (hasNested ? xmlError(nested) : undefined) ?? (name.trim() === "" ? "Give the item a name." : undefined);
  function review() {
    const names = new Set(props.map((p) => p.name));
    const unset = item.props.map((p) => p.name).filter((n) => !names.has(n));
    setRequest({
      gpoId: gpo.id, area: "preferences",
      preferences: [{ file, ops: [{ op: "update", uid: item.uid, name, set: props, unset, filters: clean(filters), ...(hasNested ? { nested } : {}) }] }],
    });
  }
  if (request) return <EditChangeDialog device={device} gpo={gpo} request={request} title={`Preference ${item.name}`} onClose={onClose} />;
  return (
    <Dialog open onClose={onClose} title={`Change ${item.name}`} description={`${item.kind}, in ${file.split("/").slice(0, 3).join("/")}`} size="lg"
      footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" disabled={Boolean(err)} onClick={review}>Review and save…</Button></>}>
      <div className="flex flex-col gap-3">
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} />
        <section aria-label="Properties"><h4 className="mb-1 text-sm font-semibold">Properties</h4><AttrRows label="Property" attrs={props} onChange={setProps} /></section>
        {hasNested && <NestedEditor kind={item.kind} value={nested} onChange={setNested} />}
        <section aria-label="Item-level targeting"><h4 className="mb-1 text-sm font-semibold">Item-level targeting</h4>
          {filters.length === 0 && <p className="mb-1 text-xs text-muted">No filter: the item applies to everyone the GPO applies to.</p>}
          <FilterEditor filters={filters} onChange={setFilters} />
        </section>
        {err && <p className="text-xs text-danger">{err}</p>}
        <Alert tone="info">Properties and filters EasyRMM does not show are kept as they are. No password can be written here.</Alert>
      </div>
    </Dialog>
  );
}

/**
 * A new preference item, added to a file the GPO has. The type comes from the file, and its class identifiers from Microsoft's table
 * (MS-GPPREF), which the server holds. A file the GPO lacks is not made: an import drops it, so the first item of a type is made in the
 * Group Policy Management Console (ADR-0083 amendment 44).
 */
function NewItemDialog({ kinds, files, device, gpo, onClose }: { kinds: PrefKind[]; files: PrefFile[]; device: Device; gpo: Gpo; onClose: () => void }) {
  const [file, setFile] = useState(files[0]?.file ?? "");
  const kind = kinds.find((k) => file.endsWith(`/Preferences/${k.dir}/${k.file}`));
  const [inner, setInner] = useState("");
  const [name, setName] = useState("");
  const [props, setProps] = useState<Attr[]>([{ name: "action", value: "U" }]);
  const [filters, setFilters] = useState<Filter[]>([]);
  const [nested, setNested] = useState<Xml[]>([]);
  const [request, setRequest] = useState<EditRequest | null>(null);
  if (!kind) return null;
  const element = kind.items.some((i) => i.name === inner) ? inner : kind.items[0]!.name;
  const err = attrError(props) ?? filterError(filters) ?? xmlError(nested) ?? (name.trim() === "" ? "Give the item a name." : undefined);
  const title = `Add ${name.trim() || "a preference item"}`;
  if (request) return <EditChangeDialog device={device} gpo={gpo} request={request} title={title} onClose={onClose} />;
  return (
    <Dialog open onClose={onClose} title="Add a preference item" description={gpo.name} size="lg"
      footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" disabled={Boolean(err)} onClick={() => setRequest({
        gpoId: gpo.id, area: "preferences",
        preferences: [{ file, ops: [{ op: "add", kind: element, name: name.trim(), set: props, filters: clean(filters), ...(nested.length > 0 ? { nested } : {}) }] }],
      })}>Review and save…</Button></>}>
      <div className="flex flex-col gap-3">
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <SelectField label="Add to" value={file} onChange={(e) => { setFile(e.target.value); setInner(""); }}>
            {files.map((f) => <option key={f.file} value={f.file}>{f.group} ({f.side === "Machine" ? "computer" : "user"})</option>)}
          </SelectField>
          <SelectField label="Kind" value={element} onChange={(e) => setInner(e.target.value)} disabled={kind.items.length < 2}>{kind.items.map((i) => <option key={i.name}>{i.name}</option>)}</SelectField>
        </div>
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} />
        <section aria-label="Properties"><h4 className="mb-1 text-sm font-semibold">Properties</h4><AttrRows label="Property" attrs={props} onChange={setProps} /></section>
        <NestedEditor key={element} kind={element} value={nested} onChange={setNested} />
        <section aria-label="Item-level targeting"><h4 className="mb-1 text-sm font-semibold">Item-level targeting</h4><FilterEditor filters={filters} onChange={setFilters} /></section>
        {err && <p className="text-xs text-danger">{err}</p>}
        <Alert tone="info">
          The properties are the attributes Microsoft&apos;s specification names for the kind, such as action, path or letter for a drive map. No password can be written here.
        </Alert>
      </div>
    </Dialog>
  );
}

/** Group Policy Preferences (ADR-0083 section 4): the items of each preference file of a GPO and their item-level targeting. */
export function PreferencesPanel({ device, gpo, canEdit, side }: { device: Device; gpo: Gpo; canEdit: boolean; side: "Machine" | "User" }) {
  const { read, model } = useEditModel<PrefModel>(device, gpo, "preferences");
  const all = model.data ?? null;
  const m = all && { ...all, files: all.files.filter((f) => f.side === side) };
  const [edit, setEdit] = useState<{ file: string; item: PrefItem } | null>(null);
  const [adding, setAdding] = useState(false);
  const [request, setRequest] = useState<{ r: EditRequest; title: string } | null>(null);
  const op = (file: string, o: Record<string, unknown>, title: string) =>
    setRequest({ title, r: { gpoId: gpo.id, area: "preferences", preferences: [{ file, ops: [o] }] } });
  return (
    <div className="flex flex-col gap-4">
      <InlineError error={read.error ?? model.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!m && !read.data?.failure && !model.error && <SkeletonTable columns={3} rows={4} />}
      {m && canEdit && m.files.some((f) => (m.kinds ?? []).some((k) => f.file.endsWith(`/Preferences/${k.dir}/${k.file}`))) && <div className="flex justify-end"><NewButton what="preference item" onClick={() => setAdding(true)} /></div>}
      {m && m.files.length === 0 && <EmptyState compact title="No preferences in this GPO">Make the first item of a type in the Group Policy Management Console: EasyRMM changes the preference files a GPO has, and cannot make the first one.</EmptyState>}
      {m && m.files.map((f) => (
        <section key={f.file} aria-label={f.file}>
          <h4 className="mb-1 text-sm font-semibold">{f.group} <span className="text-xs font-normal text-muted">({f.side === "Machine" ? "computer" : "user"})</span></h4>
          {f.items.length === 0 ? <p className="text-sm text-muted">This file has no items, or could not be read.</p> : (
            <TableWrap><table className="table-base"><tbody>
              {f.items.map((it, i) => (
                <tr key={it.uid}>
                  <td>
                    <span className="font-medium">{it.name}</span> <Badge>{it.kind}</Badge> {it.action && <Badge tone="info">{ACTION[it.action] ?? it.action}</Badge>} {it.disabled && <Badge tone="warn">disabled</Badge>}
                    {it.filters.length > 0 && <Badge tone="accent">{it.filters.length} filter{it.filters.length === 1 ? "" : "s"}</Badge>} {it.secret && <Badge tone="danger">stored password</Badge>}
                    <div className="break-all text-xs text-muted">{it.props.filter((p) => !/password/i.test(p.name)).slice(0, 4).map((p) => `${p.name}=${p.value}`).join("  ")}</div>
                  </td>
                  <td className="whitespace-nowrap text-right">
                    {canEdit && !it.secret && (
                      <>
                        <Button size="sm" variant="ghost" disabled={i === 0} onClick={() => op(f.file, { op: "move", uid: it.uid, delta: -1 }, `Move ${it.name} up`)}>Up</Button>
                        <Button size="sm" variant="ghost" disabled={i === f.items.length - 1} onClick={() => op(f.file, { op: "move", uid: it.uid, delta: 1 }, `Move ${it.name} down`)}>Down</Button>
                        <Button size="sm" variant="ghost" onClick={() => op(f.file, { op: "update", uid: it.uid, disabled: !it.disabled }, `${it.disabled ? "Enable" : "Disable"} ${it.name}`)}>{it.disabled ? "Enable" : "Disable"}</Button>
                        <Button size="sm" variant="ghost" onClick={() => op(f.file, { op: "duplicate", uid: it.uid, name: `${it.name} (copy)` }, `Copy ${it.name}`)}>Copy</Button>
                        <Button size="sm" variant="ghost" onClick={() => setEdit({ file: f.file, item: it })}>Change</Button>
                      </>
                    )}
                    {canEdit && <Button size="sm" variant="danger-ghost" onClick={() => op(f.file, { op: "remove", uid: it.uid }, `Remove ${it.name}`)}>Remove</Button>}
                    {it.secret && <span className="text-xs text-muted">Edit in the Group Policy Management Console</span>}
                  </td>
                </tr>
              ))}
            </tbody></table></TableWrap>
          )}
        </section>
      ))}
      {adding && m && <NewItemDialog kinds={m.kinds ?? []} files={m.files.filter((f) => (m.kinds ?? []).some((k) => f.file.endsWith(`/Preferences/${k.dir}/${k.file}`)))} device={device} gpo={gpo} onClose={() => setAdding(false)} />}
      {edit && <ItemDialog device={device} gpo={gpo} file={edit.file} item={edit.item} onClose={() => setEdit(null)} />}
      {request && <EditChangeDialog device={device} gpo={gpo} request={request.r} title={request.title} onClose={() => setRequest(null)} />}
    </div>
  );
}
