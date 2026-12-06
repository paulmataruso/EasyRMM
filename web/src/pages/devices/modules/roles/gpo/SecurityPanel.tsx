import { useState } from "react";
import { useApi } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Badge, Button, InlineError, SelectField, TableWrap, TextField, TextareaField } from "../../../../../components/ui";
import { SkeletonTable } from "../../skeletons";
import { NewButton } from "./NewButton";
import { failureText, useWinmodRead } from "../../winmod";
import { EditChangeDialog } from "./EditChangeDialog";
import { MODULE } from "./gpoText";
import { STARTUP_LABEL, valueText, type Area, type EditRequest, type RestrictedGroup, type SecurityModel, type SecuritySetting, type ServiceSetting, type Permission } from "./editing";
import type { Gpo } from "./types";

/** Reads a GPO's files for one area (the controller makes a backup copy and reads them, changing nothing) and the typed model the server builds. */
export function useEditModel<T>(device: Device, gpo: Gpo, area: Area) {
  const read = useWinmodRead<unknown>(device.id, `${MODULE}.backup_read`, { id: gpo.id, area });
  const ready = Boolean(read.data?.data);
  const model = useApi<T>(ready ? `/devices/${device.id}/gpo/edit/model` : null, { gpoId: gpo.id, area, at: read.data?.finishedAt ?? "" });
  return { read, model };
}

const SID = /^\*?S-1-\d{1,3}(-\d{1,10}){1,15}$/;

function principalError(items: string[]): string | undefined {
  const bad = items.find((i) => !SID.test(i.trim()));
  return bad ? `"${bad}" is not a security identifier (SID), such as S-1-5-32-544.` : undefined;
}

const lines = (s: string) => s.split(/\r?\n/).map((l) => l.trim()).filter(Boolean);

function SettingDialog({ device, gpo, setting, wellKnown, onClose }: { device: Device; gpo: Gpo; setting: SecuritySetting; wellKnown: { sid: string; name: string }[]; onClose: () => void }) {
  const [value, setValue] = useState<string>(() => {
    if (setting.kind === "principals") return ((setting.value as string[] | null) ?? []).map((p) => p.replace(/^\*/, "")).join("\n");
    return setting.present && setting.value !== null ? String(setting.value) : setting.kind === "enum" ? String(setting.options?.[0]?.value ?? 0) : "";
  });
  const [request, setRequest] = useState<EditRequest | null>(null);
  const error = (() => {
    if (setting.kind === "principals") return principalError(lines(value));
    if (setting.kind === "text") return setting.max && value.length > setting.max ? `At most ${setting.max} characters.` : undefined;
    if (setting.kind === "enum") return undefined;
    const n = Number(value);
    if (value.trim() === "" || !Number.isInteger(n)) return "Give a whole number.";
    if (setting.min !== undefined && n < setting.min) return `At least ${setting.min}.`;
    if (setting.max !== undefined && n > setting.max) return `At most ${setting.max}.`;
    return undefined;
  })();
  const wire = (): unknown => (setting.kind === "principals" ? lines(value) : setting.kind === "text" ? value : Number(value));
  if (request) return <EditChangeDialog device={device} gpo={gpo} request={request} title={setting.label} onClose={onClose} />;
  return (
    <Dialog
      open
      onClose={onClose}
      title={setting.label}
      description={setting.group}
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" disabled={Boolean(error)} onClick={() => setRequest({ gpoId: gpo.id, area: "security", security: { settings: [{ id: setting.id, value: wire() }] } })}>
            Review and save…
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3">
        {setting.help && <p className="text-sm text-muted">{setting.help}</p>}
        {setting.kind === "enum" && (
          <SelectField label="Value" value={value} onChange={(e) => setValue(e.target.value)}>
            {(setting.options ?? []).map((o) => <option key={o.value} value={o.value}>{o.label}</option>)}
          </SelectField>
        )}
        {setting.kind === "bool" && (
          <SelectField label="Value" value={value === "" ? "0" : value} onChange={(e) => setValue(e.target.value)}>
            <option value="1">Enabled</option>
            <option value="0">Disabled</option>
          </SelectField>
        )}
        {(setting.kind === "int" || setting.kind === "text") && (
          <TextField
            label={setting.unit ? `Value (${setting.unit})` : "Value"}
            value={value}
            onChange={(e) => setValue(e.target.value)}
            inputMode={setting.kind === "int" ? "numeric" : undefined}
            hint={setting.kind === "int" && setting.min !== undefined ? `From ${setting.min} to ${setting.max}.` : undefined}
            error={value !== "" ? error : undefined}
          />
        )}
        {setting.kind === "principals" && (
          <>
            <TextareaField label="Who has this right (one security identifier per line)" rows={4} value={value} onChange={(e) => setValue(e.target.value)} error={value !== "" ? error : undefined} hint="Leave empty for no one." />
            <div className="flex flex-wrap gap-1">
              {wellKnown.map((w) => (
                <Button key={w.sid} size="sm" variant="ghost" onClick={() => setValue(lines(value).includes(w.sid) ? value : [...lines(value), w.sid].join("\n"))}>+ {w.name}</Button>
              ))}
            </div>
          </>
        )}
      </div>
    </Dialog>
  );
}

/** The typed Security Settings of a GPO: account, lockout and Kerberos policy, user rights and security options. */
export function SecuritySettings({ device, gpo, canEdit, groups: only }: { device: Device; gpo: Gpo; canEdit: boolean; groups?: string[] }) {
  const { read, model } = useEditModel<SecurityModel>(device, gpo, "security");
  const [match, setMatch] = useState("");
  const [open, setOpen] = useState<SecuritySetting | null>(null);
  const [remove, setRemove] = useState<SecuritySetting | null>(null);
  const m = model.data ?? null;
  const names: Record<string, string> = Object.fromEntries((m?.wellKnown ?? []).map((w) => [w.sid, w.name]));
  const shown = (m?.settings ?? []).filter((s) => (!only || only.includes(s.group)) && (match.trim() === "" || `${s.label} ${s.group}`.toLowerCase().includes(match.trim().toLowerCase())));
  const groups = Array.from(new Set(shown.map((s) => s.group)));
  return (
    <div className="flex flex-col gap-3">
      <InlineError error={read.error ?? model.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!m && !read.data?.failure && !model.error && <SkeletonTable columns={3} rows={5} />}
      {m && (
        <>
          <p className="text-xs text-muted">
            {m.hasFile ? "From this GPO's security settings file." : "This GPO has no security settings file yet; the first change makes one."} Anything not listed here is kept as it is.
          </p>
          <TextField label="Find a setting" value={match} onChange={(e) => setMatch(e.target.value)} />
          {groups.map((g) => (
            <section key={g} aria-label={g}>
              <h4 className="mb-1 text-sm font-semibold">{g}</h4>
              <TableWrap>
                <table className="table-base">
                  <tbody>
                    {shown.filter((s) => s.group === g).map((s) => (
                      <tr key={s.id} onDoubleClick={canEdit ? () => setOpen(s) : undefined}>
                        <td className="w-1/2">{s.label}</td>
                        <td className="break-words">{s.present ? valueText(s, names) : <Badge>Not configured</Badge>}</td>
                        <td className="whitespace-nowrap text-right">
                          {canEdit && <Button size="sm" variant="ghost" onClick={() => setOpen(s)}>Change</Button>}
                          {canEdit && s.present && <Button size="sm" variant="danger-ghost" onClick={() => setRemove(s)}>Not configured</Button>}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </TableWrap>
            </section>
          ))}
        </>
      )}
      {open && m && <SettingDialog device={device} gpo={gpo} setting={open} wellKnown={m.wellKnown} onClose={() => setOpen(null)} />}
      {remove && (
        <EditChangeDialog device={device} gpo={gpo} title={`${remove.label}: Not configured`}
          request={{ gpoId: gpo.id, area: "security", security: { settings: [{ id: remove.id, remove: true }] } }} onClose={() => setRemove(null)} />
      )}
    </div>
  );
}

export type AccessPart = "groups" | "services" | "registry" | "file";

/** One of the lists of Security Settings no setting list covers: restricted groups, system services, or the registry or file system permissions. */
export function SecurityAccess({ device, gpo, canEdit, part }: { device: Device; gpo: Gpo; canEdit: boolean; part: AccessPart }) {
  const { read, model } = useEditModel<SecurityModel>(device, gpo, "security");
  const m = model.data ?? null;
  const [dlg, setDlg] = useState<null | { k: "group"; g?: RestrictedGroup } | { k: "service"; s?: ServiceSetting } | { k: "perm"; p?: Permission } | { k: "do"; request: EditRequest; title: string }>(null);
  const close = () => setDlg(null);
  return (
    <div className="flex flex-col gap-4">
      <InlineError error={read.error ?? model.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!m && !read.data?.failure && !model.error && <SkeletonTable columns={3} rows={4} />}
      {m && (
        <>
          {part === "groups" && <section aria-label="Restricted groups">
            <div className="mb-1 flex items-center justify-between"><h4 className="text-sm font-semibold">Restricted groups</h4>{canEdit && <NewButton what="restricted group" onClick={() => setDlg({ k: "group" })} />}</div>
            {m.groups.length === 0 ? <p className="text-sm text-muted">No group is restricted.</p> : (
              <TableWrap><table className="table-base"><tbody>
                {m.groups.map((g) => (
                  <tr key={g.group}>
                    <td className="break-all"><code>{g.group}</code></td>
                    <td className="break-all text-xs">{g.hasMembers ? `Members: ${g.members.join(", ") || "none"}` : ""} {g.hasMemberOf ? `Member of: ${g.memberOf.join(", ") || "none"}` : ""}</td>
                    <td className="whitespace-nowrap text-right">{canEdit && (<><Button size="sm" variant="ghost" onClick={() => setDlg({ k: "group", g })}>Change</Button><Button size="sm" variant="danger-ghost" onClick={() => setDlg({ k: "do", title: "Stop restricting a group", request: { gpoId: gpo.id, area: "security", security: { groups: [{ group: g.group, remove: true }] } } })}>Remove</Button></>)}</td>
                  </tr>
                ))}
              </tbody></table></TableWrap>
            )}
          </section>}
          {part === "services" && <section aria-label="Services">
            <div className="mb-1 flex items-center justify-between"><h4 className="text-sm font-semibold">System services</h4>{canEdit && <NewButton what="service setting" onClick={() => setDlg({ k: "service" })} />}</div>
            {m.services.length === 0 ? <p className="text-sm text-muted">No service is set by this GPO.</p> : (
              <TableWrap><table className="table-base"><tbody>
                {m.services.map((s) => (
                  <tr key={s.name}>
                    <td className="font-medium">{s.name}</td><td>{STARTUP_LABEL[s.startup] ?? s.startup}</td>
                    <td className="whitespace-nowrap text-right">{canEdit && (<><Button size="sm" variant="ghost" onClick={() => setDlg({ k: "service", s })}>Change</Button><Button size="sm" variant="danger-ghost" onClick={() => setDlg({ k: "do", title: `Stop setting ${s.name}`, request: { gpoId: gpo.id, area: "security", security: { services: [{ name: s.name, remove: true }] } } })}>Remove</Button></>)}</td>
                  </tr>
                ))}
              </tbody></table></TableWrap>
            )}
          </section>}
          {(part === "registry" || part === "file") && <section aria-label="Permissions">
            <div className="mb-1 flex items-center justify-between"><h4 className="text-sm font-semibold">{part === "registry" ? "Registry permissions" : "File system permissions"}</h4>{canEdit && <NewButton what={part === "registry" ? "registry permission" : "file permission"} onClick={() => setDlg({ k: "perm" })} />}</div>
            {m.permissions.filter((p) => p.kind === part).length === 0 ? <p className="text-sm text-muted">No permission is set by this GPO.</p> : (
              <TableWrap><table className="table-base"><tbody>
                {m.permissions.filter((p) => p.kind === part).map((p) => (
                  <tr key={`${p.kind}-${p.path}`}>
                    <td><Badge>{p.kind}</Badge> <span className="break-all">{p.path}</span><div className="break-all text-xs text-muted">{p.sddl}</div></td>
                    <td className="whitespace-nowrap text-right">{canEdit && (<><Button size="sm" variant="ghost" onClick={() => setDlg({ k: "perm", p })}>Change</Button><Button size="sm" variant="danger-ghost" onClick={() => setDlg({ k: "do", title: `Stop setting permissions on ${p.path}`, request: { gpoId: gpo.id, area: "security", security: { permissions: [{ kind: p.kind, path: p.path, remove: true }] } } })}>Remove</Button></>)}</td>
                  </tr>
                ))}
              </tbody></table></TableWrap>
            )}
          </section>}
        </>
      )}
      {dlg?.k === "group" && <GroupDialog device={device} gpo={gpo} group={dlg.g} onClose={close} />}
      {dlg?.k === "service" && <ServiceDialog device={device} gpo={gpo} service={dlg.s} onClose={close} />}
      {dlg?.k === "perm" && <PermissionDialog device={device} gpo={gpo} permission={dlg.p} defaultKind={part === "registry" ? "registry" : "file"} onClose={close} />}
      {dlg?.k === "do" && <EditChangeDialog device={device} gpo={gpo} request={dlg.request} title={dlg.title} onClose={close} />}
    </div>
  );
}

function GroupDialog({ device, gpo, group, onClose }: { device: Device; gpo: Gpo; group?: RestrictedGroup; onClose: () => void }) {
  const [sid, setSid] = useState(group?.group.replace(/^\*/, "") ?? "");
  const [members, setMembers] = useState((group?.members ?? []).map((x) => x.replace(/^\*/, "")).join("\n"));
  const [of, setOf] = useState((group?.memberOf ?? []).map((x) => x.replace(/^\*/, "")).join("\n"));
  const [hasMembers, setHasMembers] = useState(group?.hasMembers ?? true);
  const [hasOf, setHasOf] = useState(group?.hasMemberOf ?? false);
  const [request, setRequest] = useState<EditRequest | null>(null);
  const err = !SID.test(sid) ? "Give the group's security identifier (SID)." : principalError([...(hasMembers ? lines(members) : []), ...(hasOf ? lines(of) : [])]) ?? (!hasMembers && !hasOf ? "Restrict its members, the groups it belongs to, or both." : undefined);
  if (request) return <EditChangeDialog device={device} gpo={gpo} request={request} title="Restricted group" onClose={onClose} />;
  return (
    <Dialog open onClose={onClose} title={group ? "Change a restricted group" : "Restrict a group"} description="The group's members are set to exactly this list each time policy applies."
      footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" disabled={Boolean(err)} onClick={() => setRequest({ gpoId: gpo.id, area: "security", security: { groups: [{ group: sid, members: hasMembers ? lines(members) : [], memberOf: hasOf ? lines(of) : [], hasMembers, hasMemberOf: hasOf }] } })}>Review and save…</Button></>}>
      <div className="flex flex-col gap-3">
        <TextField label="Group (SID)" value={sid} onChange={(e) => setSid(e.target.value)} disabled={Boolean(group)} placeholder="S-1-5-32-544" error={sid !== "" && !SID.test(sid) ? "Not a security identifier." : undefined} />
        <label className="flex items-center gap-2 text-sm"><input type="checkbox" checked={hasMembers} onChange={(e) => setHasMembers(e.target.checked)} /> Restrict its members</label>
        {hasMembers && <TextareaField label="Members (one SID per line; empty for none)" rows={3} value={members} onChange={(e) => setMembers(e.target.value)} />}
        <label className="flex items-center gap-2 text-sm"><input type="checkbox" checked={hasOf} onChange={(e) => setHasOf(e.target.checked)} /> Restrict the groups it belongs to</label>
        {hasOf && <TextareaField label="Member of (one SID per line)" rows={3} value={of} onChange={(e) => setOf(e.target.value)} />}
        {err && sid !== "" && <p className="text-xs text-danger">{err}</p>}
      </div>
    </Dialog>
  );
}

function ServiceDialog({ device, gpo, service, onClose }: { device: Device; gpo: Gpo; service?: ServiceSetting; onClose: () => void }) {
  const [name, setName] = useState(service?.name ?? "");
  const [startup, setStartup] = useState(String(service?.startup ?? 3));
  const [request, setRequest] = useState<EditRequest | null>(null);
  const bad = !/^[A-Za-z0-9_.$ -]{1,80}$/.test(name);
  if (request) return <EditChangeDialog device={device} gpo={gpo} request={request} title={`Service ${name}`} onClose={onClose} />;
  return (
    <Dialog open onClose={onClose} title={service ? `Change ${service.name}` : "Set a service's startup"}
      footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" disabled={bad} onClick={() => setRequest({ gpoId: gpo.id, area: "security", security: { services: [{ name, startup: Number(startup) }] } })}>Review and save…</Button></>}>
      <div className="flex flex-col gap-3">
        <TextField label="Service name (not its display name)" value={name} onChange={(e) => setName(e.target.value)} disabled={Boolean(service)} error={name !== "" && bad ? "Use the service's short name, such as Spooler." : undefined} />
        <SelectField label="Startup" value={startup} onChange={(e) => setStartup(e.target.value)}>
          {Object.entries(STARTUP_LABEL).map(([v, l]) => <option key={v} value={v}>{l}</option>)}
        </SelectField>
        <p className="text-xs text-muted">The service&apos;s permissions are kept when it already has some; a new one gets Windows&apos; usual permissions.</p>
      </div>
    </Dialog>
  );
}

function PermissionDialog({ device, gpo, permission, defaultKind, onClose }: { device: Device; gpo: Gpo; permission?: Permission; defaultKind: "registry" | "file"; onClose: () => void }) {
  const [kind, setKind] = useState<"registry" | "file">(permission?.kind ?? defaultKind);
  const [path, setPath] = useState(permission?.path ?? "");
  const [mode, setMode] = useState(String(permission?.mode ?? 0));
  const [sddl, setSddl] = useState(permission?.sddl ?? "");
  const [request, setRequest] = useState<EditRequest | null>(null);
  const err = path === "" ? "Give the path." : kind === "registry" && !/^(MACHINE|USERS)\\/i.test(path) ? "A registry path starts with MACHINE\\ or USERS\\." : /["\r\n]/.test(path) ? "That path is not allowed." : !/^(D:(P|AR|PAR|AI|PAI)?(\([A-Za-z0-9;_-]*\))*)?(S:(P|AR|PAR|AI|PAI)?(\([A-Za-z0-9;_:-]*\))*)?$/.test(sddl) || sddl === "" ? "Write the permissions in SDDL form, such as D:AR(A;OICI;FA;;;BA)." : undefined;
  if (request) return <EditChangeDialog device={device} gpo={gpo} request={request} title={`Permissions on ${path}`} onClose={onClose} />;
  return (
    <Dialog open onClose={onClose} title={permission ? "Change permissions" : "Set permissions"}
      footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" disabled={Boolean(err)} onClick={() => setRequest({ gpoId: gpo.id, area: "security", security: { permissions: [{ kind, path, mode: Number(mode), sddl }] } })}>Review and save…</Button></>}>
      <div className="flex flex-col gap-3">
        <SelectField label="On a" value={kind} onChange={(e) => setKind(e.target.value as "registry" | "file")} disabled={Boolean(permission)}>
          <option value="file">File or folder</option><option value="registry">Registry key</option>
        </SelectField>
        <TextField label="Path" value={path} onChange={(e) => setPath(e.target.value)} disabled={Boolean(permission)} placeholder={kind === "file" ? "%SystemDrive%\\Data" : "MACHINE\\SOFTWARE\\Contoso"} />
        <SelectField label="Inheritance" value={mode} onChange={(e) => setMode(e.target.value)}>
          <option value="0">Propagate inheritable permissions to children</option>
          <option value="1">Replace existing permissions on children</option>
          <option value="2">Do not allow permissions on this to be replaced</option>
        </SelectField>
        <TextField label="Permissions (SDDL)" value={sddl} onChange={(e) => setSddl(e.target.value)} error={sddl !== "" && err?.startsWith("Write") ? err : undefined} />
      </div>
    </Dialog>
  );
}
