import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { formatSize } from "../../../../../lib/format";
import { Alert, Badge, Button, InlineError, SelectField, TableWrap, TextField } from "../../../../../components/ui";
import { useWinmodRead, type useWinmodChange } from "../../winmod";
import { FormDialog } from "../kit";
import type { NtfsAcl, NtfsEntry, NtfsPreview, QuotaTemplates, Quotas, Share } from "./types";

const M = "file_shares";
type Change = ReturnType<typeof useWinmodChange>;
type Props = { device: Device; share: Share; change: Change; manage: boolean; onClose: () => void };

const RIGHTS: [string, string][] = [
  ["Read", "Read"],
  ["ReadAndExecute", "Read and run"],
  ["Write", "Write"],
  ["Modify", "Change"],
  ["FullControl", "Full control"],
];
const APPLIES: [string, string][] = [
  ["folder_subfolders_files", "This folder, its subfolders and files"],
  ["folder_subfolders", "This folder and its subfolders"],
  ["folder_files", "This folder and its files"],
  ["folder_only", "This folder only"],
];

/** The size of the tree an edit rewrites: Windows touches every item below the folder, and cannot be stopped half way. */
function TreeNotice({ device, path, ack, setAck }: { device: Device; path: string; ack: boolean; setAck: (v: boolean) => void }) {
  const preview = useWinmodRead<NtfsPreview>(device.id, `${M}.ntfs_preview`, { path });
  const p = preview.data?.data;
  if (!p) return <p className="text-xs text-muted">Counting the items under the folder…</p>;
  if (!p.atLeast) return <p className="text-xs text-muted">{p.items} items under this folder; Windows updates each of them.</p>;
  return (
    <Alert tone="warn" title="A large folder">
      This folder holds at least {p.items.toLocaleString()} items. Windows rewrites every one of them: it can take hours, it loads the disk, and it cannot be cancelled once started.
      <label className="mt-2 flex items-center gap-2 text-sm">
        <input type="checkbox" checked={ack} onChange={(e) => setAck(e.target.checked)} /> I understand, go on
      </label>
    </Alert>
  );
}

/** Who may open the folder itself (NTFS), read now and changed by entry. Both gates apply: the more restrictive wins. */
export function FolderDialog({ device, share, change, manage, onClose }: Props) {
  const acl = useWinmodRead<NtfsAcl>(device.id, `${M}.ntfs_acl_get`, { path: share.path });
  const [adding, setAdding] = useState(false);
  const [removing, setRemoving] = useState<NtfsEntry | null>(null);
  const data = acl.data?.data ?? null;
  const failure = acl.data?.failure;
  return (
    <Dialog open onClose={onClose} title="Folder permissions" description={`${share.name}: ${share.path}`}>
      <div className="flex flex-col gap-3">
        <InlineError error={acl.error} />
        {failure && <Alert tone="warn">{failure.message}</Alert>}
        {!data && !failure && <p className="text-sm text-muted">Reading the folder&apos;s permissions…</p>}
        {data && (
          <>
            <p className="text-xs text-muted">
              Owner {data.owner}. {data.inheritanceBlocked ? "Inheritance from the parent folder is off." : "Entries are inherited from the parent folder."} A person gets the more restrictive of the share and these.
            </p>
            <TableWrap>
              <table className="table-base">
                <thead>
                  <tr>
                    <th scope="col">Account</th>
                    <th scope="col">Access</th>
                    <th scope="col" className="hidden sm:table-cell">Applies to</th>
                    <th scope="col"><span className="sr-only">Actions</span></th>
                  </tr>
                </thead>
                <tbody>
                  {data.entries.map((e, i) => (
                    <tr key={`${e.account}|${e.right}|${e.inheritance}|${i}`}>
                      <td className="break-all">{e.account}{e.type === "Deny" && <Badge tone="danger" className="ml-2">deny</Badge>}</td>
                      <td>{e.right}</td>
                      <td className="hidden sm:table-cell">{e.inherited ? "Inherited" : e.propagation.includes("InheritOnly") ? "Subfolders and files" : e.inheritance === "None" ? "This folder" : "This folder and below"}</td>
                      <td className="text-right whitespace-nowrap">
                        {manage && !e.inherited && <Button size="sm" variant="danger-ghost" onClick={() => { change.reset(); setRemoving(e); }}>Remove</Button>}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
            {manage && <div><Button size="sm" onClick={() => { change.reset(); setAdding(true); }}>Add an entry</Button></div>}
          </>
        )}
        <div className="flex justify-end pt-1"><Button onClick={onClose}>Close</Button></div>
      </div>
      {adding && <AddEntry device={device} share={share} change={change} onClose={() => setAdding(false)} />}
      {removing && <RemoveEntry device={device} share={share} entry={removing} change={change} onClose={() => setRemoving(null)} />}
    </Dialog>
  );
}

function AddEntry({ device, share, change, onClose }: { device: Device; share: Share; change: Change; onClose: () => void }) {
  const [account, setAccount] = useState("");
  const [right, setRight] = useState("Modify");
  const [type, setType] = useState("Allow");
  const [applies, setApplies] = useState("folder_subfolders_files");
  const [ack, setAck] = useState(false);
  const preview = useWinmodRead<NtfsPreview>(device.id, `${M}.ntfs_preview`, { path: share.path });
  const large = preview.data?.data?.atLeast ?? false;
  return (
    <FormDialog
      device={device}
      change={change}
      onClose={onClose}
      title="Add a permission entry"
      description={share.path}
      label="Add entry"
      valid={account.trim() !== "" && preview.data?.data !== undefined && (!large || ack)}
      build={() => ({
        action: `${M}.ntfs_ace_set`,
        confirmed: true,
        params: { path: share.path, account: account.trim(), right, type, appliesTo: applies, ...(large ? { largeTree: true } : {}) },
      })}
    >
      <TextField label="User or group" value={account} onChange={(e) => setAccount(e.target.value)} hint="DOMAIN\name, or a name on this computer." required />
      <SelectField label="Access" value={right} onChange={(e) => setRight(e.target.value)}>
        {RIGHTS.map(([v, l]) => <option key={v} value={v}>{l}</option>)}
      </SelectField>
      <SelectField label="Allow or deny" value={type} onChange={(e) => setType(e.target.value)}>
        <option value="Allow">Allow</option>
        <option value="Deny">Deny</option>
      </SelectField>
      <SelectField label="Applies to" value={applies} onChange={(e) => setApplies(e.target.value)}>
        {APPLIES.map(([v, l]) => <option key={v} value={v}>{l}</option>)}
      </SelectField>
      <Alert tone="info">The system and the Administrators always keep full control; a change that would take it is refused. Change or full control for Everyone, Anonymous Logon or Authenticated Users is refused. This needs a second factor.</Alert>
      <TreeNotice device={device} path={share.path} ack={ack} setAck={setAck} />
    </FormDialog>
  );
}

function RemoveEntry({ device, share, entry, change, onClose }: { device: Device; share: Share; entry: NtfsEntry; change: Change; onClose: () => void }) {
  const [ack, setAck] = useState(false);
  const preview = useWinmodRead<NtfsPreview>(device.id, `${M}.ntfs_preview`, { path: share.path });
  const large = preview.data?.data?.atLeast ?? false;
  return (
    <FormDialog
      device={device}
      change={change}
      onClose={onClose}
      title="Remove permission entries"
      description={share.path}
      label="Remove"
      valid={preview.data?.data !== undefined && (!large || ack)}
      build={() => ({
        action: `${M}.ntfs_ace_remove`,
        confirmed: true,
        params: { path: share.path, account: entry.sid ?? entry.account, ...(large ? { largeTree: true } : {}) },
      })}
    >
      <p className="text-sm">
        Remove every entry <strong>{entry.account}</strong> has on this folder itself? Entries it inherits stay. This needs a second factor.
      </p>
      <TreeNotice device={device} path={share.path} ack={ack} setAck={setAck} />
    </FormDialog>
  );
}

/** The folder's FSRM quota, when File Server Resource Manager is installed. */
export function QuotaDialog({ device, share, change, manage, onClose }: Props) {
  const quotas = useWinmodRead<Quotas>(device.id, `${M}.quota_list`, {});
  const mine = quotas.data?.data?.quotas.find((q) => q.path.toLowerCase().replace(/\\$/, "") === share.path.toLowerCase().replace(/\\$/, "")) ?? null;
  const templates = useWinmodRead<QuotaTemplates>(device.id, `${M}.quota_template_list`, {}, quotas.data?.data !== undefined);
  const [tpl, setTpl] = useState("");
  const [size, setSize] = useState("");
  const [soft, setSoft] = useState(false);
  const [below, setBelow] = useState(false);
  const mb = Number(size);
  const sizeOk = tpl !== "" || (Number.isInteger(mb) && mb >= 1);
  const usageMB = mine ? Math.round(mine.usageBytes / 1048576) : 0;
  const underUse = tpl === "" && !soft && mine !== null && sizeOk && mb < usageMB;
  const failure = quotas.data?.failure;
  const [removing, setRemoving] = useState(false);
  return (
    <>
      <FormDialog
        device={device}
        change={change}
        onClose={onClose}
        title="Folder quota"
        description={`${share.name}: ${share.path}`}
        label={mine ? "Change quota" : "Set quota"}
        valid={manage && !failure && sizeOk && (!underUse || below)}
        build={() => ({ action: `${M}.quota_set`, confirmed: true, params: tpl !== "" ? { path: share.path, template: tpl } : { path: share.path, sizeMB: mb, soft, ...(underUse ? { belowUsage: true } : {}) } })}
      >
        <InlineError error={quotas.error} />
        {failure && <Alert tone="warn">{failure.message}</Alert>}
        {!failure && !quotas.data && <p className="text-sm text-muted">Reading the quotas…</p>}
        {mine && (
          <p className="text-sm">
            Now: {mine.soft ? "soft" : "hard"} limit of {formatSize(mine.sizeBytes)}; {formatSize(mine.usageBytes)} used ({mine.percentUsed}%).
            {manage && <Button size="sm" variant="danger-ghost" className="ml-2" onClick={() => setRemoving(true)}>Remove quota</Button>}
          </p>
        )}
        {(templates.data?.data?.templates?.length ?? 0) > 0 && (
          <SelectField label="Limit from" value={tpl} onChange={(e) => setTpl(e.target.value)}>
            <option value="">A size I choose</option>
            {templates.data?.data?.templates?.map((t) => (
              <option key={t.name} value={t.name}>{t.name} ({formatSize(t.sizeBytes)}, {t.soft ? "soft" : "hard"})</option>
            ))}
          </SelectField>
        )}
        {tpl === "" && (
          <>
            <TextField label="Limit (MB)" value={size} onChange={(e) => setSize(e.target.value)} inputMode="numeric" error={size === "" || sizeOk ? undefined : "Use a whole number of megabytes."} required />
            <label className="flex items-center gap-2 text-sm">
              <input type="checkbox" checked={soft} onChange={(e) => setSoft(e.target.checked)} /> Soft limit (report only, writes are not stopped)
            </label>
          </>
        )}
        {underUse && (
          <Alert tone="warn" title="Below what the folder holds">
            The folder already holds about {usageMB} MB. A hard limit lower than that stops writes at once.
            <label className="mt-2 flex items-center gap-2 text-sm">
              <input type="checkbox" checked={below} onChange={(e) => setBelow(e.target.checked)} /> Set it anyway
            </label>
          </Alert>
        )}
      </FormDialog>
      {removing && (
        <FormDialog
          device={device}
          change={change}
          onClose={() => setRemoving(false)}
          title="Remove quota"
          description={share.path}
          label="Remove quota"
          valid
          build={() => ({ action: `${M}.quota_remove`, confirmed: true, params: { path: share.path } })}
        >
          <p className="text-sm">Remove the limit from this folder? The files stay.</p>
        </FormDialog>
      )}
    </>
  );
}
