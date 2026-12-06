import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, Badge, Button, EmptyState, InlineError, SelectField, TableWrap, TextField } from "../../../../../components/ui";
import { SkeletonTable } from "../../skeletons";
import { NewButton } from "./NewButton";
import { failureText, useWinmodRead } from "../../winmod";
import { GpoChangeDialog } from "./GpoChange";
import { MODULE } from "./gpoText";
import type { Gpo } from "./types";

interface Collection { collection: string; mode: string; rules: number }
interface Rule { collection: string; id: string; name: string; description: string; sid: string; action: string; kind: "path" | "publisher" | "hash" | "other"; condition: string }
interface AppLockerList { gpoId: string; found: boolean; sha256: string; collections: Collection[]; rules: Rule[]; truncated: boolean }

const expect = (g: Gpo) => ({ expectComputerVersion: g.computer.directory, expectUserVersion: g.user.directory });
const dflt = (g: Gpo) => (g.default ? g.name : undefined);

const COLLECTION: Record<string, string> = { Exe: "Executable files", Msi: "Windows Installer files", Script: "Scripts", Dll: "DLL files", Appx: "Packaged apps" };
const MODE: Record<string, string> = { NotConfigured: "Not configured", AuditOnly: "Audit only", Enabled: "Enforced" };
const GROUPS = [{ sid: "S-1-1-0", name: "Everyone" }, { sid: "S-1-5-32-544", name: "Administrators" }, { sid: "S-1-5-32-545", name: "Users" }, { sid: "S-1-5-11", name: "Authenticated Users" }];

const SID = /^S-1-\d{1,10}(-\d{1,10}){1,15}$/;
const VERSION = /^(\*|\d{1,5}(\.\d{1,5}){0,3})$/;
const HASH = /^0x[0-9A-Fa-f]{64}$/;
const FILE = /^[^"<>|*?/\\\u0000-\u001f]{1,255}$/;
// eslint-disable-next-line no-control-regex
const PATH = /^[^"<>|\u0000-\u001f]{1,260}$/;

const sidName = (sid: string) => GROUPS.find((g) => g.sid === sid)?.name ?? sid;

function RuleDialog({ device, gpo, list, collection, rule, onClose }: { device: Device; gpo: Gpo; list: AppLockerList; collection: string; rule: Rule | null; onClose: () => void }) {
  const [coll, setColl] = useState(rule?.collection ?? collection);
  const [name, setName] = useState(rule?.name ?? "");
  const [description, setDescription] = useState(rule?.description ?? "");
  const [sid, setSid] = useState(rule?.sid ?? "S-1-1-0");
  const [action, setAction] = useState(rule?.action ?? "Allow");
  const [kind, setKind] = useState<"path" | "publisher" | "hash">(rule && rule.kind !== "other" ? rule.kind : "path");
  const [path, setPath] = useState(rule?.kind === "path" ? rule.condition : "");
  const [publisher, setPublisher] = useState(rule?.kind === "publisher" ? rule.condition : "");
  const [product, setProduct] = useState("*");
  const [binary, setBinary] = useState("*");
  const [low, setLow] = useState("*");
  const [high, setHigh] = useState("*");
  const [hash, setHash] = useState("");
  const [file, setFile] = useState("");
  const [length, setLength] = useState("0");
  const errors = [
    name.trim() === "" ? "Give the rule a name." : "",
    !SID.test(sid.trim()) ? "The user or group is a security identifier (SID), such as S-1-5-21-…, or one from the list." : "",
    kind === "path" && !PATH.test(path) ? "A path or a pattern such as %PROGRAMFILES%\\Contoso\\*." : "",
    kind === "publisher" && publisher.trim() === "" ? "The publisher is the signer's name, such as O=CONTOSO, L=REDMOND, S=WA, C=US." : "",
    kind === "publisher" && (!VERSION.test(low) || !VERSION.test(high)) ? "A version is * or numbers such as 1.2.3.4." : "",
    kind === "hash" && !HASH.test(hash) ? "The SHA-256 hash is 0x and 64 hexadecimal digits." : "",
    kind === "hash" && !FILE.test(file) ? "The file name is a name, without a path." : "",
    kind === "hash" && !/^\d{1,10}$/.test(length) ? "The file length is a number of bytes." : "",
  ].filter(Boolean);
  const params: Record<string, unknown> = {
    id: gpo.id, collection: coll, baseSha256: list.sha256, ...(rule ? { ruleId: rule.id } : {}), name: name.trim(), description, sid: sid.trim(), action, kind,
    ...(kind === "path" ? { path } : {}),
    ...(kind === "publisher" ? { publisherName: publisher.trim(), productName: product, binaryName: binary, lowVersion: low, highVersion: high } : {}),
    ...(kind === "hash" ? { hashData: hash, sourceFileName: file, sourceFileLength: Number(length) } : {}),
    ...expect(gpo),
  };
  return (
    <GpoChangeDialog device={device} title={rule ? `Change the rule ${rule.name}` : "Add an AppLocker rule"} description={gpo.name} label="Save" valid={errors.length === 0}
      onClose={onClose} op={{ action: "applocker_rule_set", params, subject: `${gpo.name}: ${name}` }} defaultName={dflt(gpo)}>
      <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
        <SelectField label="Collection" value={coll} onChange={(e) => setColl(e.target.value)} disabled={Boolean(rule)}>{Object.entries(COLLECTION).map(([k, v]) => <option key={k} value={k}>{v}</option>)}</SelectField>
        <SelectField label="Kind of rule" value={kind} onChange={(e) => setKind(e.target.value as typeof kind)} disabled={Boolean(rule)}>
          <option value="path">Path</option><option value="publisher">Publisher</option><option value="hash">File hash</option>
        </SelectField>
        <SelectField label="Action" value={action} onChange={(e) => setAction(e.target.value)}><option>Allow</option><option>Deny</option></SelectField>
        <TextField label="Applies to (SID)" value={sid} onChange={(e) => setSid(e.target.value)} list="applocker-groups" />
        <datalist id="applocker-groups">{GROUPS.map((g) => <option key={g.sid} value={g.sid}>{g.name}</option>)}</datalist>
      </div>
      <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} required />
      <TextField label="Description" value={description} onChange={(e) => setDescription(e.target.value)} />
      {kind === "path" && <TextField label="Path" value={path} onChange={(e) => setPath(e.target.value)} placeholder="%PROGRAMFILES%\Contoso\*" />}
      {kind === "publisher" && (
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <TextField label="Publisher" value={publisher} onChange={(e) => setPublisher(e.target.value)} placeholder="O=CONTOSO, L=REDMOND, S=WA, C=US" />
          <TextField label="Product name" value={product} onChange={(e) => setProduct(e.target.value)} />
          <TextField label="File name" value={binary} onChange={(e) => setBinary(e.target.value)} />
          <div className="grid grid-cols-2 gap-3">
            <TextField label="Version from" value={low} onChange={(e) => setLow(e.target.value)} />
            <TextField label="Version to" value={high} onChange={(e) => setHigh(e.target.value)} />
          </div>
        </div>
      )}
      {kind === "hash" && (
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <TextField label="SHA-256 hash" value={hash} onChange={(e) => setHash(e.target.value)} placeholder="0x…" />
          <TextField label="File name" value={file} onChange={(e) => setFile(e.target.value)} />
          <TextField label="File length (bytes)" value={length} onChange={(e) => setLength(e.target.value)} />
        </div>
      )}
      {errors.map((e) => <p key={e} className="text-xs text-danger">{e}</p>)}
      <p className="text-xs text-muted">A backup of the GPO is kept first. The change is refused when someone else changed the policy since this page read it.</p>
    </GpoChangeDialog>
  );
}

function ModeDialog({ device, gpo, list, c, onClose }: { device: Device; gpo: Gpo; list: AppLockerList; c: Collection; onClose: () => void }) {
  const [mode, setMode] = useState(c.mode);
  return (
    <GpoChangeDialog device={device} title={`${COLLECTION[c.collection]}: enforcement`} description={gpo.name} label="Save" valid={mode !== c.mode} onClose={onClose}
      op={{ action: "applocker_mode_set", params: { id: gpo.id, collection: c.collection, baseSha256: list.sha256, mode, ...expect(gpo) }, subject: `${gpo.name}: ${c.collection} ${mode}` }} defaultName={dflt(gpo)}>
      <SelectField label="Mode" value={mode} onChange={(e) => setMode(e.target.value)}>
        {Object.entries(MODE).map(([k, v]) => <option key={k} value={k}>{v}</option>)}
      </SelectField>
      {mode === "Enabled" && <Alert tone="warn">An enforced collection blocks whatever no Allow rule covers. Run it in audit mode first and read the AppLocker events on a few computers. The change is refused when the collection has no Allow rule for Administrators.</Alert>}
    </GpoChangeDialog>
  );
}

/** AppLocker in a GPO (ADR-0083 amendment 43): the rule collections, their enforcement mode and their rules, through Microsoft's AppLocker cmdlets. */
export function AppLockerPanel({ device, gpo, canEdit }: { device: Device; gpo: Gpo; canEdit: boolean }) {
  const read = useWinmodRead<AppLockerList>(device.id, `${MODULE}.applocker_list`, { id: gpo.id });
  const [rule, setRule] = useState<{ r: Rule | null; collection: string } | null>(null);
  const [mode, setMode] = useState<Collection | null>(null);
  const [remove, setRemove] = useState<Rule | null>(null);
  const [defaults, setDefaults] = useState<string | null>(null);
  const d = read.data?.data ?? null;
  return (
    <div className="flex flex-col gap-4">
      <InlineError error={read.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!d && !read.data?.failure && <SkeletonTable columns={4} rows={5} />}
      {d && (
        <>
          <section aria-label="Rule collections">
            <h4 className="mb-1 text-sm font-semibold">Rule collections</h4>
            <TableWrap><table className="table-base">
              <thead><tr><th scope="col">Collection</th><th scope="col">Mode</th><th scope="col">Rules</th><th scope="col"><span className="sr-only">Actions</span></th></tr></thead>
              <tbody>
                {d.collections.map((c) => (
                  <tr key={c.collection}>
                    <td className="font-medium">{COLLECTION[c.collection] ?? c.collection}</td>
                    <td><Badge tone={c.mode === "Enabled" ? "warn" : c.mode === "AuditOnly" ? "info" : "neutral"}>{MODE[c.mode] ?? c.mode}</Badge></td>
                    <td>{c.rules}</td>
                    <td className="whitespace-nowrap text-right">
                      {canEdit && (
                        <>
                          <NewButton what={`${COLLECTION[c.collection] ?? c.collection} rule`} onClick={() => setRule({ r: null, collection: c.collection })} />
                          {c.collection !== "Appx" && <Button size="sm" variant="ghost" onClick={() => setDefaults(c.collection)}>Add the default rules…</Button>}
                          <Button size="sm" variant="ghost" onClick={() => setMode(c)}>Change mode…</Button>
                        </>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table></TableWrap>
          </section>
          <section aria-label="Rules">
            <h4 className="mb-1 text-sm font-semibold">Rules ({d.rules.length}{d.truncated ? "+" : ""})</h4>
            {!d.found && <p className="mb-1 text-xs text-muted">This GPO has no AppLocker policy yet. The first rule makes it.</p>}
            {d.rules.length === 0 ? <EmptyState compact title="No AppLocker rules">This GPO sets none.</EmptyState> : (
              <TableWrap><table className="table-base">
                <thead><tr><th scope="col">Rule</th><th scope="col">Applies to</th><th scope="col">Condition</th><th scope="col"><span className="sr-only">Actions</span></th></tr></thead>
                <tbody>
                  {d.rules.map((r) => (
                    <tr key={r.id}>
                      <td><span className="font-medium">{r.name}</span> <Badge tone={r.action === "Allow" ? "ok" : "danger"}>{r.action}</Badge><div className="text-xs text-muted">{COLLECTION[r.collection] ?? r.collection}</div></td>
                      <td className="text-xs">{sidName(r.sid)}</td>
                      <td className="break-all text-xs"><Badge>{r.kind}</Badge> {r.condition}</td>
                      <td className="whitespace-nowrap text-right">
                        {canEdit && (
                          <>
                            {r.kind !== "other" && <Button size="sm" variant="ghost" onClick={() => setRule({ r, collection: r.collection })}>Change</Button>}
                            <Button size="sm" variant="danger-ghost" onClick={() => setRemove(r)}>Remove</Button>
                          </>
                        )}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table></TableWrap>
            )}
          </section>
        </>
      )}
      {d && rule && <RuleDialog device={device} gpo={gpo} list={d} collection={rule.collection} rule={rule.r} onClose={() => setRule(null)} />}
      {d && mode && <ModeDialog device={device} gpo={gpo} list={d} c={mode} onClose={() => setMode(null)} />}
      {d && remove && (
        <GpoChangeDialog device={device} title={`Remove the rule ${remove.name}`} description={gpo.name} label="Remove" danger onClose={() => setRemove(null)}
          op={{ action: "applocker_rule_remove", params: { id: gpo.id, collection: remove.collection, baseSha256: d.sha256, ruleId: remove.id, ...expect(gpo) }, subject: `${gpo.name}: ${remove.name}` }} defaultName={dflt(gpo)}>
          <p className="text-sm">The rule is taken out of the policy. The change is refused when the collection is enforced and this is its last Allow rule for Administrators. A backup is kept first.</p>
        </GpoChangeDialog>
      )}
      {d && defaults && (
        <GpoChangeDialog device={device} title={`Add the default ${COLLECTION[defaults]} rules`} description={gpo.name} label="Add" onClose={() => setDefaults(null)}
          op={{ action: "applocker_defaults", params: { id: gpo.id, collection: defaults, baseSha256: d.sha256, ...expect(gpo) }, subject: `${gpo.name}: default ${defaults} rules` }} defaultName={dflt(gpo)}>
          <p className="text-sm">Microsoft&apos;s default rules by path: everyone may run what is in the Windows and Program Files folders, and Administrators may run everything. Rules that are already there are not added twice.</p>
        </GpoChangeDialog>
      )}
    </div>
  );
}
