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
import type { Gpo } from "./types";

interface Entry {
  folder: string; folderName: string; sid: string; mode: "path" | "local" | "parent" | "other"; fullPath: string; parentFolder: string; relativePath: string;
  excludeFolders: string[]; moveContents: boolean; exclusive: boolean; relocateOnMove: boolean; flags: string;
}
interface Model { versions: Versions; hasFile: boolean; folders: { guid: string; name: string }[]; entries: Entry[] }

const SID = /^S-1-\d{1,10}(-\d{1,10}){1,15}$/;
const UNC = /^\\\\[A-Za-z0-9._-]{1,255}\\[^"<>|*?\r\n]{1,240}$/;
const REL = /^[^\\"<>|*?\r\n/:][^"<>|*?\r\n/:]{0,200}$/;
// Everyone and Authenticated Users are the groups most redirections are for; a domain group is entered by its SID.
const WELL_KNOWN = [{ sid: "S-1-1-0", name: "Everyone" }, { sid: "S-1-5-11", name: "Authenticated Users" }, { sid: "S-1-5-32-545", name: "Users" }];

const MODE_TEXT: Record<string, string> = { path: "Redirected to a path", local: "Local (the default place)", parent: "Follows another folder", other: "Other options" };

function EntryDialog({ model, entry, device, gpo, onClose }: { model: Model; entry: Entry | null; device: Device; gpo: Gpo; onClose: () => void }) {
  const [folder, setFolder] = useState(entry?.folder ?? model.folders[0]!.guid);
  const [sid, setSid] = useState(entry?.sid ?? "S-1-1-0");
  const [mode, setMode] = useState<"path" | "local" | "parent">(entry && entry.mode !== "other" ? entry.mode : "path");
  const [path, setPath] = useState(entry?.fullPath ?? "");
  const [parent, setParent] = useState(entry?.parentFolder || model.folders[0]!.guid);
  const [relative, setRelative] = useState(entry?.relativePath ?? "");
  const [exclude, setExclude] = useState<string[]>(entry?.excludeFolders.map((g) => g.replace(/^\{?/, "{").replace(/\}?$/, "}").toUpperCase()) ?? []);
  const [move, setMove] = useState(entry?.moveContents ?? true);
  const [exclusive, setExclusive] = useState(entry?.exclusive ?? true);
  const [relocate, setRelocate] = useState(entry?.relocateOnMove ?? false);
  const [request, setRequest] = useState<EditRequest | null>(null);
  const name = model.folders.find((f) => f.guid === folder)?.name ?? folder;
  const errors = [
    !SID.test(sid.trim()) ? "The group is a security identifier (SID), such as S-1-5-21-…, or one from the list." : "",
    mode === "path" && !UNC.test(path) ? "The destination is a UNC path such as \\\\server\\share\\%USERNAME%\\Documents." : "",
    mode === "parent" && parent === folder ? "A folder cannot follow itself." : "",
    mode === "parent" && relative && !REL.test(relative) ? "The relative path does not start with a backslash." : "",
  ].filter(Boolean);
  const edit = {
    op: "set", folder, sid: sid.trim(), mode, moveContents: move, exclusive, relocateOnMove: relocate,
    ...(mode === "path" ? { fullPath: path } : {}), ...(mode === "parent" ? { parentFolder: parent, ...(relative ? { relativePath: relative } : {}) } : {}),
    ...(exclude.length > 0 ? { excludeFolders: exclude } : {}),
  };
  if (request) return <EditChangeDialog device={device} gpo={gpo} request={request} title={`Redirect ${name}`} onClose={onClose} />;
  return (
    <Dialog open onClose={onClose} title={entry ? `Change the redirection of ${entry.folderName}` : "Redirect a folder"} description={gpo.name} size="lg"
      footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" disabled={errors.length > 0} onClick={() => setRequest({ gpoId: gpo.id, area: "redirection", redirection: [edit] })}>Review and save…</Button></>}>
      <div className="flex flex-col gap-3">
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <SelectField label="Folder" value={folder} onChange={(e) => setFolder(e.target.value)} disabled={Boolean(entry)}>
            {model.folders.map((f) => <option key={f.guid} value={f.guid}>{f.name}</option>)}
          </SelectField>
          <TextField label="Applies to the members of (SID)" value={sid} onChange={(e) => setSid(e.target.value)} disabled={Boolean(entry)} list="redirection-groups" />
          <datalist id="redirection-groups">{WELL_KNOWN.map((w) => <option key={w.sid} value={w.sid}>{w.name}</option>)}</datalist>
        </div>
        <SelectField label="Where it goes" value={mode} onChange={(e) => setMode(e.target.value as typeof mode)}>
          <option value="path">To a path on a file server</option>
          <option value="local">Back to the default place on the computer</option>
          <option value="parent">Follow another folder (a folder under it)</option>
        </SelectField>
        {mode === "path" && <TextField label="Path" value={path} onChange={(e) => setPath(e.target.value)} placeholder="\\fileserver\home\%USERNAME%\Documents" hint="Use %USERNAME% so each person gets a folder." />}
        {mode === "parent" && (
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <SelectField label="Follow" value={parent} onChange={(e) => setParent(e.target.value)}>{model.folders.map((f) => <option key={f.guid} value={f.guid}>{f.name}</option>)}</SelectField>
            <TextField label="Folder name under it" value={relative} onChange={(e) => setRelative(e.target.value)} placeholder="Music" />
          </div>
        )}
        <fieldset className="flex flex-col gap-1">
          <legend className="text-sm font-semibold">Options</legend>
          <label className="flex items-center gap-2 text-sm"><input type="checkbox" checked={move} onChange={(e) => setMove(e.target.checked)} /> Move the contents to the new place</label>
          <label className="flex items-center gap-2 text-sm"><input type="checkbox" checked={exclusive} onChange={(e) => setExclusive(e.target.checked)} /> Give the user exclusive access to the new folder</label>
          <label className="flex items-center gap-2 text-sm"><input type="checkbox" checked={relocate} onChange={(e) => setRelocate(e.target.checked)} /> When the policy no longer applies, move the contents back</label>
        </fieldset>
        {mode !== "local" && (
          <fieldset className="flex flex-col gap-1">
            <legend className="text-sm font-semibold">Folders that keep their own place</legend>
            <div className="flex flex-wrap gap-3">
              {model.folders.filter((f) => f.guid !== folder).map((f) => (
                <label key={f.guid} className="flex items-center gap-1 text-sm">
                  <input type="checkbox" checked={exclude.includes(f.guid)} onChange={(e) => setExclude(e.target.checked ? [...exclude, f.guid] : exclude.filter((x) => x !== f.guid))} /> {f.name}
                </label>
              ))}
            </div>
          </fieldset>
        )}
        {errors.map((e) => <p key={e} className="text-xs text-danger">{e}</p>)}
        <Alert tone="info">
          The change is made in the GPO&apos;s folder redirection file for Windows Vista and later, with a backup first and a read-back after. Where a person is in more than one group, the first group in the list that matches applies.
          Make sure the file share exists and its permissions let people create their folders; EasyRMM does not change the share.
        </Alert>
      </div>
    </Dialog>
  );
}

/** Folder Redirection of a GPO (ADR-0083 amendment 42): the entries of its fdeploy1.ini, changed through a backup and Import-GPO. */
export function RedirectionPanel({ device, gpo, canEdit }: { device: Device; gpo: Gpo; canEdit: boolean }) {
  const { read, model } = useEditModel<Model>(device, gpo, "redirection");
  const m = model.data ?? null;
  const [edit, setEdit] = useState<{ e: Entry | null } | null>(null);
  const [remove, setRemove] = useState<EditRequest | null>(null);
  const [removeName, setRemoveName] = useState("");
  const group = (sid: string) => WELL_KNOWN.find((w) => w.sid === sid)?.name ?? sid;
  return (
    <div className="flex flex-col gap-4">
      <InlineError error={read.error ?? model.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!m && !read.data?.failure && !model.error && <SkeletonTable columns={4} rows={3} />}
      {m && canEdit && m.hasFile && <div className="flex justify-end"><NewButton what="folder redirection" onClick={() => setEdit({ e: null })} /></div>}
      {m && !m.hasFile && <EmptyState compact title="No folder redirection">This GPO redirects no folder. Make the first redirection in the Group Policy Management Console: EasyRMM changes the redirection file a GPO has, and cannot make the first one.</EmptyState>}
      {m && m.hasFile && m.entries.length === 0 && <EmptyState compact title="No folder redirection">This GPO redirects no folder.</EmptyState>}
      {m && m.entries.length > 0 && (
        <TableWrap><table className="table-base">
          <thead><tr><th scope="col">Folder</th><th scope="col">For</th><th scope="col">Where</th><th scope="col"><span className="sr-only">Actions</span></th></tr></thead>
          <tbody>
            {m.entries.map((e) => (
              <tr key={`${e.folder}-${e.sid}`}>
                <td className="font-medium">{e.folderName || e.folder}</td>
                <td className="text-xs">{group(e.sid)}</td>
                <td className="break-all text-xs">
                  <Badge tone={e.mode === "other" ? "warn" : "info"}>{MODE_TEXT[e.mode]}</Badge> {e.mode === "path" && e.fullPath}
                  {e.excludeFolders.length > 0 && <div className="text-muted">{e.excludeFolders.length} folder(s) excluded</div>}
                </td>
                <td className="whitespace-nowrap text-right">
                  {canEdit && e.mode !== "other" && <Button size="sm" variant="ghost" onClick={() => setEdit({ e })}>Change</Button>}
                  {canEdit && (
                    <Button size="sm" variant="danger-ghost" onClick={() => { setRemoveName(e.folderName || e.folder); setRemove({ gpoId: gpo.id, area: "redirection", redirection: [{ op: "remove", folder: e.folder, sid: e.sid }] }); }}>Remove</Button>
                  )}
                </td>
              </tr>
            ))}
          </tbody>
        </table></TableWrap>
      )}
      {edit && m && <EntryDialog model={m} entry={edit.e} device={device} gpo={gpo} onClose={() => setEdit(null)} />}
      {remove && <EditChangeDialog device={device} gpo={gpo} request={remove} title={`Remove the redirection of ${removeName}`} onClose={() => setRemove(null)} />}
    </div>
  );
}
