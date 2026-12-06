import { useState, type FormEvent } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, Badge, Button, EmptyState, InlineError, SelectField, TableWrap, TextField } from "../../../../../components/ui";
import { SkeletonTable } from "../../skeletons";
import { NewButton } from "./NewButton";
import { failureText, useWinmodRead } from "../../winmod";
import { RegistryRemoveDialog, RegistrySetDialog } from "./RegistryDialogs";
import { MODULE } from "./gpoText";
import { HIVE, registryKeyError, type RegEntry, type RegList, type RegScope } from "./registry";
import type { Gpo, GpoDetail } from "./types";

type Open = { k: "set"; mode: "policy" | "preference"; entry?: RegEntry } | { k: "remove"; mode: "policy" | "preference"; entry: RegEntry };

/**
 * Registry-based settings of one GPO (ADR-0083 section 3, slice 2): the values under a key, as Microsoft's Get-GPRegistryValue
 * lists them, and the changes through Set-GPRegistryValue, Remove-GPRegistryValue and the preference cmdlets. This is how a
 * setting no template describes is edited. A change keeps a backup, shows its before and after in the audit and, for a GPO
 * linked where many computers look, goes to a second person.
 */
export function RegistryPanel({ device, gpo, writable, canEdit }: { device: Device; gpo: Gpo; writable: boolean; canEdit: boolean }) {
  const detail = useWinmodRead<GpoDetail>(device.id, `${MODULE}.gpo_get`, { id: gpo.id });
  const fresh: Gpo = detail.data?.data ?? gpo;
  const [scope, setScope] = useState<RegScope>("computer");
  const [draft, setDraft] = useState("HKLM\\Software\\Policies");
  const [key, setKey] = useState("");
  const [open, setOpen] = useState<Open | null>(null);
  const keyError = registryKeyError(scope, draft);
  const read = useWinmodRead<RegList>(device.id, `${MODULE}.reg_list`, { id: gpo.id, scope, key }, key !== "");
  const list = read.data?.data ?? null;
  const can = canEdit && writable && !read.data?.offline;

  function show(e: FormEvent) {
    e.preventDefault();
    if (!keyError) setKey(draft.trim());
  }
  function pickScope(next: RegScope) {
    setScope(next);
    setDraft(`${HIVE[next]}\\Software\\Policies`);
    setKey("");
  }

  return (
    <>
      <div className="flex flex-col gap-3">
        {can && (
          <div className="flex justify-end gap-2">
            <NewButton what="registry policy" onClick={() => setOpen({ k: "set", mode: "policy" })} />
            <NewButton what="registry preference" onClick={() => setOpen({ k: "set", mode: "preference" })} />
          </div>
        )}
        <p className="text-xs text-muted">
          A policy is enforced and removed when the GPO stops applying. A preference is set once and stays. Both are written by
          Microsoft&apos;s own Group Policy commands, and a backup of the GPO is kept before each change.
        </p>
        <form onSubmit={show} className="grid grid-cols-1 items-end gap-3 md:grid-cols-[10rem_1fr_auto]">
          <SelectField label="Configuration" value={scope} onChange={(e) => pickScope(e.target.value as RegScope)}>
            <option value="computer">Computer (HKLM)</option>
            <option value="user">User (HKCU)</option>
          </SelectField>
          <TextField label="Show the values under this key" value={draft} onChange={(e) => setDraft(e.target.value)} error={draft !== "" && keyError ? keyError : undefined} />
          <Button type="submit" disabled={Boolean(keyError)}>Show</Button>
        </form>
        <InlineError error={read.error} />
        {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
        {key !== "" && !list && !read.data?.failure && <SkeletonTable columns={4} rows={3} />}
        {list && list.entries.length === 0 && <EmptyState compact title="No policies under this key">Nothing is configured here in this GPO, or the key does not exist in it.</EmptyState>}
        {list && list.entries.length > 0 && (
          <TableWrap>
            <table className="table-base">
              <thead>
                <tr><th scope="col">Key</th><th scope="col">Name</th><th scope="col">Type</th><th scope="col">Value</th><th scope="col"><span className="sr-only">Actions</span></th></tr>
              </thead>
              <tbody>
                {list.entries.map((e) => (
                  <tr key={`${e.key}\\${e.name}`} onDoubleClick={can ? () => setOpen({ k: "set", mode: "policy", entry: e }) : undefined}>
                    <td className="break-all text-xs">{e.key}</td>
                    <td className="font-medium">{e.name}</td>
                    <td>{e.type}</td>
                    <td className="break-all">
                      {e.value}
                      {e.state && e.state !== "Set" && <Badge tone="warn" className="ml-2">{e.state}</Badge>}
                    </td>
                    <td className="whitespace-nowrap text-right">
                      {can && (
                        <>
                          <Button size="sm" variant="ghost" onClick={() => setOpen({ k: "set", mode: "policy", entry: e })}>Change</Button>
                          <Button size="sm" variant="danger-ghost" onClick={() => setOpen({ k: "remove", mode: "policy", entry: e })}>Not configured</Button>
                        </>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
        {list?.truncated && <Alert tone="warn">More than 300 values are under this key. Show a deeper key to see the rest.</Alert>}
        {!can && <p className="text-xs text-muted">Changes need the Group Policy edit permission, and the controller the domain&apos;s changes go through.</p>}
      </div>
      {open?.k === "set" && <RegistrySetDialog device={device} gpo={fresh} mode={open.mode} scope={scope} entry={open.entry} defaultKey={key || draft} onClose={() => setOpen(null)} />}
      {open?.k === "remove" && <RegistryRemoveDialog device={device} gpo={fresh} mode={open.mode} scope={scope} entry={open.entry} onClose={() => setOpen(null)} />}
    </>
  );
}
