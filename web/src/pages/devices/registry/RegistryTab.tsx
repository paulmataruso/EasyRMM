import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent } from "react";
import { ChevronDown, ChevronRight, Download, Eye, FolderPlus, FolderTree, Upload, Users, Link2, Lock, Pencil, Plus, RefreshCw, Search, Trash2 } from "lucide-react";
import { apiUrl, errorMessage } from "../../../api/client";
import type { Device, RegistryHive, RegistryQuery, RegistryResult, RegistryValue, RegistryView } from "../../../api/types";
import { Alert, Badge, Button, Card, cx, EmptyState, Input, Segmented, Spinner, TableWrap } from "../../../components/ui";
import { formatDateTime, formatRelative } from "../../../lib/format";
import { HIVE_NAMES, locationKey, locationText, same, STATE_TEXT, stoppedText, typeName, valueData, valueName, viewName, type Location } from "./registryText";
import type { JobTarget } from "../../../components/JobTargets";
import { startQuery } from "./runQuery";
import { ChangesCard } from "./ChangesCard";
import { EditDialog, type EditAction } from "./EditDialog";
import { BulkChangeDialog } from "./BulkChangeDialog";
import { ImportDialog } from "./ImportDialog";
import { RevealDialog } from "./RevealDialog";
import { isEditableType } from "./registryEdit";
import { RowMenu, type RowMenuItem } from "../../../nav/RowMenu";
import { useUrlState } from "../../../lib/urlState";

/** The roots the tree offers. HKEY_CLASSES_ROOT is the computer's part, as ADR-0067 says; HKEY_CURRENT_USER asks which user. */
const ROOTS: { id: string; label: string; hive: RegistryHive | "HKCU" }[] = [
  { id: "HKLM", label: HIVE_NAMES.HKLM, hive: "HKLM" },
  { id: "HKU", label: HIVE_NAMES.HKU, hive: "HKU" },
  { id: "HKCR", label: "HKEY_CLASSES_ROOT (the computer's part)", hive: "HKCR" },
  { id: "HKCC", label: HIVE_NAMES.HKCC, hive: "HKCC" },
  { id: "HKCU", label: "HKEY_CURRENT_USER (choose a user)", hive: "HKCU" },
];

interface Loaded {
  result: RegistryResult;
}

/**
 * A Windows device's registry (ADR-0067): a tree of keys and a list of values, an address bar, search and export.
 * Every read is a job the agent runs as a builtin; the page follows it and says when it was read. Needs registry.view.
 * With registry.edit (`canEdit`) a key and its values can be created, changed and deleted (ADR-0067, Writes), and the
 * Changes list offers undo.
 */
export function RegistryPanel({ device, canEdit = false, canReveal = false, canRemoveData = false }: { device: Device; canEdit?: boolean; canReveal?: boolean; canRemoveData?: boolean }) {
  const [view, setView] = useState<RegistryView>("64");
  // The key on show is in the URL (?key=HKLM\SOFTWARE), so Back returns to the key before.
  const url = useUrlState();
  const keyText = url.get("key");
  const selected = useMemo((): Location | null => {
    const [hive, ...path] = keyText.split("\\");
    return hive && hive in HIVE_NAMES ? { hive: hive as RegistryHive, path } : null;
  }, [keyText]);
  const show = (l: Location) => url.go({ key: [l.hive, ...l.path].join("\\") });
  const [address, setAddress] = useState("");
  const [loaded, setLoaded] = useState<Record<string, Loaded>>({});
  const [busy, setBusy] = useState<Record<string, boolean>>({});
  const [error, setError] = useState<string | null>(null);
  const [expanded, setExpanded] = useState<Record<string, boolean>>({});
  const [filter, setFilter] = useState("");
  const [term, setTerm] = useState("");
  const [found, setFound] = useState<{ result: RegistryResult; at: Location; term: string } | null>(null);
  const [searching, setSearching] = useState(false);
  const [exporting, setExporting] = useState(false);
  const [edit, setEdit] = useState<EditAction | null>(null);
  const [importing, setImporting] = useState(false);
  const [bulk, setBulk] = useState<Location | null>(null);
  // The devices a change can be made on at once: this device's group, site and organization.
  const bulkTargets = useMemo((): JobTarget[] => {
    const t: JobTarget[] = [];
    if (device.deviceGroupId) t.push({ kind: "group", id: device.deviceGroupId, label: `Group ${device.deviceGroupName ?? ""}`.trim() });
    t.push({ kind: "site", id: device.siteId, label: `Site ${device.siteName}` }, { kind: "organization", id: device.organizationId, label: `Organization ${device.organizationName}` });
    return t;
  }, [device]);
  const [revealing, setRevealing] = useState<{ loc: Location; value: RegistryValue } | null>(null);
  const [menu, setMenu] = useState<{ anchor: HTMLElement; label: string; items: RowMenuItem[] } | null>(null);
  const [changesKey, setChangesKey] = useState(0);
  const open = useRef<string | null>(null);

  const cacheKey = useCallback((l: Location) => `${view}|${locationKey(l)}`, [view]);

  const queryOf = useCallback((l: Location, extra: Partial<RegistryQuery> = {}): RegistryQuery => ({ op: "list", view, hive: l.hive, path: l.path, ...extra }), [view]);

  /** Reads one key and keeps what came back; a read that is no longer wanted is canceled if it has not started. */
  const load = useCallback(
    async (l: Location, force = false) => {
      const key = cacheKey(l);
      if (!force && (loaded[key] || busy[key])) return;
      setBusy((b) => ({ ...b, [key]: true }));
      setError(null);
      try {
        const { run, result } = await startQuery(device.id, queryOf(l));
        open.current = run.runId;
        const r = await result;
        setLoaded((m) => ({ ...m, [key]: { result: r } }));
      } catch (e) {
        setError(errorMessage(e));
      } finally {
        setBusy((b) => ({ ...b, [key]: false }));
      }
    },
    [busy, cacheKey, device.id, loaded, queryOf],
  );

  // A new view is another set of keys: start again from the same place.
  const first = useRef(true);
  useEffect(() => {
    if (first.current) {
      first.current = false;
      return;
    }
    if (selected) void load(selected, true);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [view]);

  // Whatever chose the key (the tree, the address bar, Back or a reload): write it in the address bar and read it.
  useEffect(() => {
    setFilter("");
    if (!selected) return setAddress("");
    setAddress(locationText(selected));
    void load(selected);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [selected]);
  // Choosing the key already on show reads it again only if it was never read.
  const select = (l: Location) => {
    show(l);
    void load(l);
  };

  const go = async (e: FormEvent) => {
    e.preventDefault();
    if (!address.trim()) return;
    setError(null);
    try {
      const { run, result } = await startQuery(device.id, { op: "list", view, text: address.trim() });
      const loc: Location = { hive: run.hive, path: run.path };
      setBusy((b) => ({ ...b, [cacheKey(loc)]: true }));
      setAddress(locationText(loc));
      show(loc);
      const r = await result;
      setLoaded((m) => ({ ...m, [cacheKey(loc)]: { result: r } }));
      setBusy((b) => ({ ...b, [cacheKey(loc)]: false }));
    } catch (err) {
      setError(errorMessage(err));
    }
  };

  const current = selected ? loaded[cacheKey(selected)]?.result : undefined;
  const loadingNow = selected ? busy[cacheKey(selected)] === true : false;
  const values = useMemo(() => {
    const all = current?.values ?? [];
    const f = filter.trim().toLowerCase();
    return f ? all.filter((v) => valueName(v).toLowerCase().includes(f) || valueData(v).toLowerCase().includes(f)) : all;
  }, [current, filter]);

  const readValue = async (v: RegistryValue) => {
    if (!selected) return;
    setError(null);
    try {
      const { result } = await startQuery(device.id, queryOf(selected, { op: "value", valueName: v.name }));
      const r = await result;
      const one = r.values?.[0];
      if (!one) return;
      setLoaded((m) => {
        const k = cacheKey(selected);
        const cur = m[k];
        if (!cur) return m;
        return { ...m, [k]: { result: { ...cur.result, values: cur.result.values?.map((x) => (x.name === v.name ? one : x)) } } };
      });
    } catch (err) {
      setError(errorMessage(err));
    }
  };

  const search = async (e: FormEvent) => {
    e.preventDefault();
    if (!selected || !term.trim()) return;
    setSearching(true);
    setError(null);
    try {
      const { result } = await startQuery(device.id, queryOf(selected, { op: "search", term: term.trim() }));
      setFound({ result: await result, at: selected, term: term.trim() });
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setSearching(false);
    }
  };

  const exportKey = async (format: "reg" | "json", at: Location | null = selected) => {
    if (!at) return;
    setExporting(true);
    setError(null);
    try {
      const { run, result } = await startQuery(device.id, queryOf(at, { op: "export" }));
      const r = await result;
      if (r.state !== "reported") throw new Error(r.reason || STATE_TEXT[r.state]);
      if (!r.complete) throw new Error("The export did not finish: export a smaller key.");
      const a = document.createElement("a");
      a.href = apiUrl(`/job-runs/${run.runId}/export`, { format });
      a.download = "";
      document.body.appendChild(a);
      a.click();
      a.remove();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setExporting(false);
    }
  };

  const offline = !device.online;

  /**
   * The right-click menu of a key in the tree: the same actions as the buttons above the values and as the dialogs they open
   * (ADR-0067, The console), for the key that was pressed. Every tree offers its row's actions the same way.
   */
  const keyMenu = (loc: Location, anchor: HTMLElement) => {
    select(loc);
    const root = loc.path.length === 0;
    const items: RowMenuItem[] = [{ key: "refresh", label: "Refresh", icon: <RefreshCw className="size-4" aria-hidden />, disabled: offline, onSelect: () => void load(loc, true) }];
    if (canEdit) {
      items.push(
        { key: "newKey", label: "New key", icon: <FolderPlus className="size-4" aria-hidden />, disabled: offline, onSelect: () => setEdit({ kind: "newKey", loc }) },
        { key: "newValue", label: "New value", icon: <Plus className="size-4" aria-hidden />, disabled: offline || root, onSelect: () => setEdit({ kind: "value", loc }) },
        { key: "deleteKey", label: "Delete key", icon: <Trash2 className="size-4" aria-hidden />, tone: "danger", disabled: offline || root, onSelect: () => setEdit({ kind: "deleteKey", loc }) },
        { key: "import", label: "Import .reg", icon: <Upload className="size-4" aria-hidden />, disabled: offline, onSelect: () => setImporting(true) },
        { key: "bulk", label: "Change on many devices…", icon: <Users className="size-4" aria-hidden />, onSelect: () => setBulk(loc) },
      );
    }
    items.push(
      { key: "exportReg", label: "Export .reg", icon: <Download className="size-4" aria-hidden />, disabled: offline || exporting, onSelect: () => void exportKey("reg", loc) },
      { key: "exportJson", label: "Export JSON", icon: <Download className="size-4" aria-hidden />, disabled: offline || exporting, onSelect: () => void exportKey("json", loc) },
    );
    setMenu({ anchor, label: `Actions for ${locationText(loc)}`, items });
  };

  /** The right-click menu of a value row: what its buttons do. */
  const valueMenu = (v: RegistryValue, anchor: HTMLElement) => {
    if (!selected) return;
    const loc = selected;
    const items: RowMenuItem[] = [];
    if (v.noData && !v.denied) items.push({ key: "read", label: "Read", icon: <Eye className="size-4" aria-hidden />, disabled: offline, onSelect: () => void readValue(v) });
    if (v.masked && canReveal) items.push({ key: "reveal", label: "Reveal", icon: <Eye className="size-4" aria-hidden />, disabled: offline, onSelect: () => setRevealing({ loc, value: v }) });
    if (canEdit) {
      items.push(
        { key: "edit", label: "Edit", icon: <Pencil className="size-4" aria-hidden />, disabled: offline || v.denied === true || !isEditableType(v.type), onSelect: () => setEdit({ kind: "value", loc, value: v }) },
        { key: "delete", label: "Delete", icon: <Trash2 className="size-4" aria-hidden />, tone: "danger", disabled: offline, onSelect: () => setEdit({ kind: "deleteValue", loc, value: v }) },
      );
    }
    if (items.length === 0) return;
    setMenu({ anchor, label: `Actions for ${valueName(v)}`, items });
  };

  /** A change was made (or tried): read the key again and the Changes list. */
  const afterEdit = (changed: boolean) => {
    setEdit(null);
    if (!changed) return;
    setChangesKey((n) => n + 1);
    if (selected) void load(selected, true);
  };

  return (
    <div className="flex flex-col gap-4">
      <Card padded>
        <div className="flex flex-col gap-3" role="group" aria-label="Registry header">
          <div className="flex flex-wrap items-center gap-2 text-sm">
            <span className="font-medium">{device.name}</span>
            <span className="text-muted">
              {device.organizationName} / {device.siteName}
            </span>
            <Badge tone={device.online ? "ok" : "warn"}>{device.online ? "Online" : "Offline"}</Badge>
            <Badge tone="info" title={view === "32" ? "The x86 view: keys under HKEY_LOCAL_MACHINE\\SOFTWARE are under WOW6432Node" : "The machine's own view"}>
              {viewName(view)}
            </Badge>
            {current?.key && (
              <span className="text-muted" title={current.key.kernel}>
                Physical key <code className="break-all">{current.key.kernel}</code>
              </span>
            )}
            {current?.readAt && (
              <span className="ml-auto text-muted" title={formatDateTime(current.readAt)}>
                Read at {new Date(current.readAt).toLocaleTimeString("en-GB")}
              </span>
            )}
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <Segmented<RegistryView>
              label="Registry view"
              value={view}
              onChange={setView}
              options={[
                { value: "64", label: "64-bit" },
                { value: "32", label: "32-bit" },
              ]}
            />
            <form className="flex min-w-0 flex-1 gap-2" onSubmit={(e) => void go(e)}>
              <Input aria-label="Address" className="min-w-0 flex-1 font-mono" placeholder="HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft" value={address} onChange={(e) => setAddress(e.target.value)} disabled={offline} />
              <Button type="submit" disabled={offline || !address.trim()}>
                Go
              </Button>
            </form>
            <Button onClick={() => selected && void load(selected, true)} disabled={offline || !selected || loadingNow} icon={<RefreshCw className="size-4" aria-hidden />}>
              Refresh
            </Button>
            {canEdit && (
              <Button onClick={() => setImporting(true)} disabled={offline} icon={<Upload className="size-4" aria-hidden />}>
                Import .reg
              </Button>
            )}
            {canEdit && (
              <Button onClick={() => setBulk(selected ?? { hive: "HKLM", path: [] })} icon={<Users className="size-4" aria-hidden />}>
                Change on many devices…
              </Button>
            )}
          </div>
          {offline && (
            <Alert tone="warn" title="This device is offline">
              Last seen {device.lastSeenAt ? formatRelative(device.lastSeenAt) : "never"}. No reads are sent while it is offline.
            </Alert>
          )}
          {error && (
            <Alert tone="danger" title="The registry could not be read">
              {error}
            </Alert>
          )}
        </div>
      </Card>

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-3">
        <Card title="Keys" padded={false} className="lg:col-span-1">
          <div role="tree" aria-label="Registry keys" className="max-h-[32rem] overflow-auto p-2 text-sm">
            {ROOTS.map((r) =>
              r.hive === "HKCU" ? (
                <UserRoots key={r.id} label={r.label} deviceId={device.id} view={view} offline={offline} selected={selected} onSelect={select} />
              ) : (
                <KeyNode
                  key={r.id}
                  label={r.label}
                  loc={{ hive: r.hive, path: [] }}
                  depth={0}
                  view={view}
                  loaded={loaded}
                  busy={busy}
                  expanded={expanded}
                  setExpanded={setExpanded}
                  selected={selected}
                  onSelect={select}
                  load={load}
                  offline={offline}
                  onMenu={keyMenu}
                />
              ),
            )}
          </div>
        </Card>

        <div className="flex min-w-0 flex-col gap-4 lg:col-span-2">
          <Card
            title={selected ? locationText(selected) : "Values"}
            actions={
              selected && (
                <div className="flex flex-wrap items-center gap-2">
                  {canEdit && (
                    <>
                      <Button size="sm" onClick={() => setEdit({ kind: "newKey", loc: selected })} disabled={offline} icon={<FolderPlus className="size-4" aria-hidden />}>
                        New key
                      </Button>
                      <Button size="sm" onClick={() => setEdit({ kind: "value", loc: selected })} disabled={offline || selected.path.length === 0} icon={<Plus className="size-4" aria-hidden />}>
                        New value
                      </Button>
                      <Button size="sm" variant="danger-ghost" onClick={() => setEdit({ kind: "deleteKey", loc: selected })} disabled={offline || selected.path.length === 0} icon={<Trash2 className="size-4" aria-hidden />}>
                        Delete key
                      </Button>
                    </>
                  )}
                  <Button size="sm" onClick={() => void exportKey("reg")} disabled={offline || exporting} icon={<Download className="size-4" aria-hidden />}>
                    Export .reg
                  </Button>
                  <Button size="sm" onClick={() => void exportKey("json")} disabled={offline || exporting}>
                    Export JSON
                  </Button>
                </div>
              )
            }
            padded={false}
          >
            {!selected && <EmptyState compact title="Choose a key" icon={<FolderTree className="size-5" aria-hidden />}>Open a hive on the left, or type a path above.</EmptyState>}
            {selected && loadingNow && !current && <Spinner label="Reading the key…" className="p-4" />}
            {selected && current && <ResultBody result={current} filter={filter} setFilter={setFilter} values={values} onOpen={(name) => select({ hive: selected.hive, path: [...selected.path, name] })} readValue={(v) => void readValue(v)} onEdit={canEdit && !offline ? (v) => setEdit({ kind: "value", loc: selected, value: v }) : undefined} onDelete={canEdit && !offline ? (v) => setEdit({ kind: "deleteValue", loc: selected, value: v }) : undefined} onReveal={canReveal && !offline ? (v) => setRevealing({ loc: selected, value: v }) : undefined} onMenu={valueMenu} />}
          </Card>

          {selected && (
            <Card title="Search">
              <form className="flex flex-wrap items-center gap-2" onSubmit={(e) => void search(e)}>
                <Input aria-label="Search term" className="min-w-0 flex-1" placeholder="Part of a key name, value name or text" maxLength={256} value={term} onChange={(e) => setTerm(e.target.value)} disabled={offline} />
                <Button type="submit" disabled={offline || searching || !term.trim()} icon={<Search className="size-4" aria-hidden />}>
                  Search below this key
                </Button>
              </form>
              {searching && <Spinner label="Searching…" className="mt-3" />}
              {found && !searching && <SearchResults found={found} onOpen={(path) => select({ hive: found.at.hive, path })} />}
            </Card>
          )}
        </div>
      </div>
      <ChangesCard device={device} canUndo={canEdit && !offline} canRemoveData={canRemoveData} refreshKey={changesKey} onChanged={() => selected && void load(selected, true)} />
      {menu && (
        <RowMenu
          anchor={menu.anchor}
          label={menu.label}
          items={menu.items}
          onClose={(returnFocus) => {
            const anchor = menu.anchor;
            setMenu(null);
            if (returnFocus) anchor.focus();
          }}
        />
      )}
      {revealing && <RevealDialog device={device} view={view} loc={revealing.loc} value={revealing.value} onClose={() => setRevealing(null)} />}
      {bulk && <BulkChangeDialog open onClose={() => setBulk(null)} targets={bulkTargets} initial={{ hive: bulk.hive, path: bulk.path }} />}
      {edit && <EditDialog device={device} view={view} action={edit} onClose={afterEdit} />}
      {importing && (
        <ImportDialog
          device={device}
          view={view}
          onClose={(changed) => {
            setImporting(false);
            if (changed) afterEdit(true);
          }}
        />
      )}
    </div>
  );
}

function ResultBody({ result, filter, setFilter, values, onOpen, readValue, onEdit, onDelete, onReveal, onMenu }: { result: RegistryResult; filter: string; setFilter: (s: string) => void; values: RegistryValue[]; onOpen: (name: string) => void; readValue: (v: RegistryValue) => void; onEdit?: (v: RegistryValue) => void; onDelete?: (v: RegistryValue) => void; onReveal?: (v: RegistryValue) => void; onMenu: (v: RegistryValue, anchor: HTMLElement) => void }) {
  if (result.state !== "reported" && result.state !== "unknown") {
    return (
      <div className="p-4">
        <Alert tone={result.state === "refused" ? "warn" : "info"} title={STATE_TEXT[result.state]}>
          {result.reason}
        </Alert>
      </div>
    );
  }
  return (
    <div className="flex flex-col gap-3 p-3">
      {result.state === "unknown" && (
        <Alert tone="warn" title={STATE_TEXT.unknown}>
          {result.reason}
        </Alert>
      )}
      {(result.subkeys?.length ?? 0) > 0 && (
        <ul aria-label="Subkeys" className="flex flex-wrap gap-1.5">
          {result.subkeys?.map((s) => (
            <li key={s.name}>
              <button
                type="button"
                className={cx("inline-flex items-center gap-1 rounded-md border border-line px-2 py-1 text-xs hover:bg-hover", s.state === "refused" && "opacity-60")}
                disabled={s.state === "refused" || s.state === "denied"}
                onClick={() => onOpen(s.name)}
                title={s.state === "link" ? `Link to ${s.target}` : s.rule ? `Refused by EasyRMM: ${s.rule}` : s.state === "denied" ? "Access denied" : undefined}
              >
                {s.state === "link" && <Link2 className="size-3" aria-hidden />}
                {s.state === "refused" && <Lock className="size-3" aria-hidden />}
                {s.label ? `${s.name} (${s.label}, loaded)` : s.name}
                {s.state === "refused" && <span className="text-muted">Refused by EasyRMM</span>}
                {s.state === "denied" && <span className="text-muted">access denied</span>}
                {s.state === "link" && <span className="text-muted">link</span>}
              </button>
            </li>
          ))}
        </ul>
      )}
      {result.end?.moreSubkeys && <p className="text-xs text-muted">More subkeys than one page shows; use the address bar or search.</p>}
      <div className="flex items-center gap-2">
        <Input aria-label="Filter the values shown" className="max-w-xs" placeholder="Filter the values shown" value={filter} onChange={(e) => setFilter(e.target.value)} />
        <span className="text-xs text-muted">{result.key ? `${result.key.values.toLocaleString("en-US")} values, ${result.key.subkeys.toLocaleString("en-US")} subkeys` : ""}</span>
      </div>
      <TableWrap>
        <table className="w-full text-left text-sm">
          <thead>
            <tr className="text-xs text-muted">
              <th className="py-1 pr-3">Name</th>
              <th className="py-1 pr-3">Type</th>
              <th className="py-1 pr-3">Data</th>
              {(onEdit || onDelete) && <th className="py-1" />}
            </tr>
          </thead>
          <tbody>
            {values.map((v) => (
              <tr
                key={v.name}
                className="border-t border-line align-top"
                aria-haspopup="menu"
                onContextMenu={(e) => {
                  e.preventDefault();
                  onMenu(v, e.currentTarget);
                }}
              >
                <td className="py-1 pr-3 font-mono break-all">{valueName(v)}</td>
                <td className="py-1 pr-3 whitespace-nowrap">{typeName(v.type)}</td>
                <td className="py-1 pr-3 font-mono break-all">
                  {v.masked ? <Badge tone="neutral" icon={<Lock className="size-3" aria-hidden />}>Masked</Badge> : valueData(v)}
                  {v.masked && onReveal && (
                    <Button size="sm" className="ml-2" aria-label={`Reveal ${valueName(v)}`} onClick={() => onReveal(v)} icon={<Eye className="size-3.5" aria-hidden />}>
                      Reveal
                    </Button>
                  )}
                  {v.noData && !v.denied && (
                    <Button size="sm" className="ml-2" onClick={() => readValue(v)}>
                      Read
                    </Button>
                  )}
                  {v.cut && <span className="ml-1 text-xs text-muted">(cut)</span>}
                </td>
                {(onEdit || onDelete) && (
                  <td className="py-1 whitespace-nowrap">
                    {onEdit && (
                      <Button size="sm" aria-label={`Edit ${valueName(v)}`} disabled={v.denied || !isEditableType(v.type)} title={isEditableType(v.type) ? undefined : "The editor does not change this type"} onClick={() => onEdit(v)} icon={<Pencil className="size-3.5" aria-hidden />}>
                        Edit
                      </Button>
                    )}
                    {onDelete && (
                      <Button size="sm" variant="danger-ghost" className="ml-1" aria-label={`Delete ${valueName(v)}`} onClick={() => onDelete(v)} icon={<Trash2 className="size-3.5" aria-hidden />}>
                        Delete
                      </Button>
                    )}
                  </td>
                )}
              </tr>
            ))}
            {values.length === 0 && (
              <tr>
                <td colSpan={onEdit || onDelete ? 4 : 3} className="py-3 text-center text-muted">
                  {filter ? "No value matches the filter." : "This key has no values."}
                </td>
              </tr>
            )}
          </tbody>
        </table>
      </TableWrap>
      {result.end?.moreValues && <p className="text-xs text-muted">More values than one page shows.</p>}
    </div>
  );
}

function SearchResults({ found, onOpen }: { found: { result: RegistryResult; at: Location; term: string }; onOpen: (path: string[]) => void }) {
  const r = found.result;
  if (r.state !== "reported" && r.state !== "unknown") {
    return <p className="mt-3 text-sm text-muted">{r.reason || STATE_TEXT[r.state]}</p>;
  }
  const matches = r.matches ?? [];
  return (
    <div className="mt-3 flex flex-col gap-2 text-sm">
      <p className="text-muted">
        {matches.length.toLocaleString("en-US")} {matches.length === 1 ? "match" : "matches"} for “{found.term}”
        {r.end?.visited ? ` in ${r.end.visited.toLocaleString("en-US")} keys` : ""}.
        {r.end?.stoppedBy && (
          <>
            {" "}
            Stopped at {stoppedText(r.end.stoppedBy)}
            {r.end.firstUnvisited ? <>; the first key it did not visit: <code>{r.end.firstUnvisited.join("\\")}</code></> : ""}.
          </>
        )}
      </p>
      <ul aria-label="Search matches" className="max-h-72 overflow-auto">
        {matches.map((m, i) => (
          <li key={i} className="flex flex-wrap items-baseline gap-2 border-t border-line py-1">
            <Badge tone="neutral">{m.kind === "key" ? "Key name" : m.kind === "valueName" ? "Value name" : m.kind === "data" ? "Data" : "Link, not followed"}</Badge>
            <button type="button" className="font-mono text-xs break-all text-accent hover:underline" onClick={() => onOpen(m.path)}>
              {m.path.join("\\") || "(the key searched)"}
            </button>
            {m.name !== undefined && m.kind !== "key" && m.kind !== "link" && <span className="font-mono text-xs">{m.name === "" ? "(Default)" : m.name}</span>}
          </li>
        ))}
      </ul>
    </div>
  );
}

function KeyNode(props: {
  label: string;
  loc: Location;
  depth: number;
  view: RegistryView;
  loaded: Record<string, Loaded>;
  busy: Record<string, boolean>;
  expanded: Record<string, boolean>;
  setExpanded: (f: (e: Record<string, boolean>) => Record<string, boolean>) => void;
  selected: Location | null;
  onSelect: (l: Location) => void;
  load: (l: Location, force?: boolean) => Promise<void>;
  offline: boolean;
  /** Opens the key's right-click menu, anchored at the row. */
  onMenu: (l: Location, anchor: HTMLElement) => void;
  state?: "link" | "denied" | "refused" | "";
  rule?: string;
}) {
  const { label, loc, depth, view, loaded, busy, expanded, setExpanded, selected, onSelect, load, offline, onMenu, state, rule } = props;
  const key = `${view}|${locationKey(loc)}`;
  const isOpen = expanded[key] === true;
  const result = loaded[key]?.result;
  const blocked = state === "refused" || state === "denied";
  const toggle = () => {
    setExpanded((e) => ({ ...e, [key]: !isOpen }));
    if (!isOpen && !loaded[key] && !offline) void load(loc);
  };
  return (
    <div role="none">
      <div
        role="treeitem"
        aria-expanded={isOpen}
        aria-selected={selected !== null && same(selected, loc)}
        aria-haspopup="menu"
        className="flex items-center"
        style={{ paddingLeft: depth * 12 }}
        onContextMenu={(e) => {
          if (blocked || offline) return;
          e.preventDefault();
          onMenu(loc, e.currentTarget);
        }}
        onKeyDown={(e) => {
          if (blocked || offline) return;
          if (e.key === "ContextMenu" || (e.key === "F10" && e.shiftKey)) {
            e.preventDefault();
            onMenu(loc, e.currentTarget);
          }
        }}
      >
        <button type="button" className="p-1 text-muted" aria-label={isOpen ? `Collapse ${label}` : `Expand ${label}`} onClick={toggle} disabled={blocked || offline}>
          {isOpen ? <ChevronDown className="size-4" aria-hidden /> : <ChevronRight className="size-4" aria-hidden />}
        </button>
        <button
          type="button"
          className={cx("min-w-0 flex-1 truncate rounded px-1.5 py-0.5 text-left hover:bg-hover", selected && same(selected, loc) && "bg-hover font-medium", blocked && "opacity-60")}
          onClick={() => {
            if (!offline) onSelect(loc);
          }}
          disabled={blocked || offline}
          title={rule ? `Refused by EasyRMM: ${rule}` : state === "denied" ? "Access denied" : state === "link" ? "A link: opened only where it stays in the same hive and passes the refusals" : label}
        >
          {label}
          {state === "refused" && <span className="ml-1 text-xs text-muted">Refused by EasyRMM</span>}
        </button>
        {busy[key] && <Spinner label="Reading…" className="size-4" />}
      </div>
      {isOpen && result?.subkeys && (
        <div role="group">
          {result.subkeys.map((s) => (
            <KeyNode key={s.name} {...props} label={s.label ? `${s.name} (${s.label})` : s.name} loc={{ hive: loc.hive, path: [...loc.path, s.name] }} depth={depth + 1} state={s.state} rule={s.rule} />
          ))}
        </div>
      )}
    </div>
  );
}

/** HKEY_CURRENT_USER: the SYSTEM account's hive is not the user's, so a loaded user hive is chosen under HKEY_USERS. */
function UserRoots({ label, deviceId, view, offline, selected, onSelect }: { label: string; deviceId: string; view: RegistryView; offline: boolean; selected: Location | null; onSelect: (l: Location) => void }) {
  const [open, setOpen] = useState(false);
  const [users, setUsers] = useState<{ sid: string; label?: string }[] | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const toggle = async () => {
    setOpen(!open);
    if (open || users || offline) return;
    try {
      const { result } = await startQuery(deviceId, { op: "list", view, hive: "HKU", path: [] });
      const r = await result;
      setUsers((r.subkeys ?? []).filter((s) => !s.name.toUpperCase().endsWith("_CLASSES") && s.state !== "refused").map((s) => ({ sid: s.name, label: s.label })));
    } catch (e) {
      setErr(errorMessage(e));
    }
  };
  return (
    <div role="none">
      <div role="treeitem" aria-expanded={open} className="flex items-center">
        <button type="button" className="p-1 text-muted" aria-label={open ? `Collapse ${label}` : `Expand ${label}`} onClick={() => void toggle()} disabled={offline}>
          {open ? <ChevronDown className="size-4" aria-hidden /> : <ChevronRight className="size-4" aria-hidden />}
        </button>
        <span className="px-1.5 py-0.5">{label}</span>
      </div>
      {open && (
        <div role="group" className="pl-6">
          {err && <p className="text-xs text-danger">{err}</p>}
          {users?.length === 0 && <p className="text-xs text-muted">No user hive is loaded.</p>}
          {users?.map((u) => (
            <button
              key={u.sid}
              type="button"
              className={cx("block w-full truncate rounded px-1.5 py-0.5 text-left hover:bg-hover", selected?.hive === "HKU" && selected.path[0] === u.sid && "bg-hover font-medium")}
              onClick={() => onSelect({ hive: "HKU", path: [u.sid] })}
            >
              {u.label ? `${u.label}, loaded` : `${u.sid}, loaded`}
            </button>
          ))}
        </div>
      )}
    </div>
  );
}
