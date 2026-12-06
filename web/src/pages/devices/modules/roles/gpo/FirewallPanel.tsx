import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, Badge, Button, EmptyState, InlineError, SelectField, TableWrap, TextField } from "../../../../../components/ui";
import { SkeletonTable } from "../../skeletons";
import { NewButton } from "./NewButton";
import type { EditRequest, Versions } from "./editing";
import { failureText, useWinmodRead } from "../../winmod";
import { Dialog } from "../../../../../components/Dialog";
import { EditChangeDialog } from "./EditChangeDialog";
import { GpoChangeDialog } from "./GpoChange";
import { useEditModel } from "./SecurityPanel";
import { MODULE } from "./gpoText";
import type { Gpo } from "./types";

export interface FwRule {
  name: string; displayName: string; description: string; group: string; enabled: boolean; direction: string; action: string; profile: string;
  protocol: string; localPort: string; remotePort: string; localAddress: string; remoteAddress: string; program: string;
}
export interface FwProfile {
  name: string; enabled: string; defaultInbound: string; defaultOutbound: string; logAllowed: string; logBlocked: string; logFile: string; logSizeKb: number;
}
export interface FwList {
  gpoId: string; rules: FwRule[]; profiles: FwProfile[]; truncated: boolean;
}

const expect = (g: Gpo) => ({ expectComputerVersion: g.computer.directory, expectUserVersion: g.user.directory });
const PORTS = /^(Any|RPC|RPCEPMap|Teredo|IPHTTPSIn|IPHTTPSOut|\d{1,5}(-\d{1,5})?)(,(Any|RPC|RPCEPMap|Teredo|IPHTTPSIn|IPHTTPSOut|\d{1,5}(-\d{1,5})?)){0,19}$/;
const ADDRS = /^(Any|LocalSubnet|DNS|DHCP|WINS|DefaultGateway|Internet|Intranet|IntranetRemoteAccess|PlayToDevice|[0-9A-Fa-f:.]{2,45}(\/\d{1,3})?(-[0-9A-Fa-f:.]{2,45})?)(,(Any|LocalSubnet|DNS|DHCP|WINS|DefaultGateway|Internet|Intranet|IntranetRemoteAccess|PlayToDevice|[0-9A-Fa-f:.]{2,45}(\/\d{1,3})?(-[0-9A-Fa-f:.]{2,45})?)){0,19}$/;
const PROGRAM = /^(Any|System|([A-Za-z]:|%[A-Za-z]+%)\\[^"<>|*?\r\n]{1,250})$/;

const dash = (v: string) => (v === "" ? "—" : v);

function RuleDialog({ device, gpo, rule, onClose, viaImport = false }: { device: Device; gpo: Gpo; rule: FwRule | null; onClose: () => void; viaImport?: boolean }) {
  const [request, setRequest] = useState<EditRequest | null>(null);
  const [displayName, setName] = useState(rule?.displayName ?? "");
  const [direction, setDirection] = useState(rule?.direction ?? "Inbound");
  const [action, setAction] = useState(rule?.action ?? "Allow");
  const [enabled, setEnabled] = useState(rule?.enabled ?? true);
  const [profile, setProfile] = useState(rule?.profile.replace(/\s/g, "") || "Any");
  const [protocol, setProtocol] = useState(rule?.protocol || "Any");
  const [localPort, setLocalPort] = useState(rule?.localPort ?? "");
  const [remotePort, setRemotePort] = useState(rule?.remotePort ?? "");
  const [localAddress, setLocalAddress] = useState(rule?.localAddress ?? "");
  const [remoteAddress, setRemoteAddress] = useState(rule?.remoteAddress ?? "");
  const [program, setProgram] = useState(rule?.program ?? "");
  const [description, setDescription] = useState(rule?.description ?? "");
  const portsOk = protocol === "TCP" || protocol === "UDP";
  const errors = [
    displayName.trim() === "" ? "Give the rule a name." : "",
    !/^(Any|(Domain|Private|Public)(,(Domain|Private|Public)){0,2})$/.test(profile) ? "Profiles are Any, or Domain, Private and Public separated by commas." : "",
    (localPort || remotePort) && !portsOk && (localPort !== "Any" || remotePort !== "Any") ? "Ports go with the TCP or UDP protocol." : "",
    localPort && !PORTS.test(localPort) ? "Local ports are numbers or ranges separated by commas, such as 80,443,8000-8010." : "",
    remotePort && !PORTS.test(remotePort) ? "Remote ports are numbers or ranges separated by commas." : "",
    localAddress && !ADDRS.test(localAddress) ? "Addresses, ranges, subnets such as 10.0.0.0/8, or LocalSubnet, separated by commas." : "",
    remoteAddress && !ADDRS.test(remoteAddress) ? "Addresses, ranges, subnets such as 10.0.0.0/8, or LocalSubnet, separated by commas." : "",
    program && !PROGRAM.test(program) ? "A full path such as C:\\Tools\\app.exe or %SystemRoot%\\System32\\x.exe, or Any." : "",
  ].filter(Boolean);
  const params: Record<string, unknown> = {
    id: gpo.id, ...(rule ? { ruleName: rule.name } : {}), displayName: displayName.trim(), direction, action, enabled, profile, protocol, description,
    ...(localPort ? { localPort } : {}), ...(remotePort ? { remotePort } : {}), ...(localAddress ? { localAddress } : {}), ...(remoteAddress ? { remoteAddress } : {}),
    ...(program ? { program } : {}), ...expect(gpo),
  };
  const title = rule ? `Change the rule ${rule.displayName}` : "Add a firewall rule";
  const importRequest = (): EditRequest => ({
    gpoId: gpo.id, area: "firewall",
    firewall: [{
      name: rule?.name ?? "",
      fields: {
        displayName: displayName.trim(), description, direction, action, enabled, profile, protocol,
        localPort: localPort || "Any", remotePort: remotePort || "Any", localAddress: localAddress || "Any", remoteAddress: remoteAddress || "Any", program: program || "Any",
      },
    }],
  });
  if (viaImport && request) return <EditChangeDialog device={device} gpo={gpo} request={request} title={title} onClose={onClose} />;
  const form = (
    <>
      <TextField label="Name" value={displayName} onChange={(e) => setName(e.target.value)} required />
      <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
        <SelectField label="Direction" value={direction} onChange={(e) => setDirection(e.target.value)}><option>Inbound</option><option>Outbound</option></SelectField>
        <SelectField label="Action" value={action} onChange={(e) => setAction(e.target.value)}><option>Allow</option><option>Block</option></SelectField>
        <SelectField label="State" value={enabled ? "1" : "0"} onChange={(e) => setEnabled(e.target.value === "1")}><option value="1">Enabled</option><option value="0">Disabled</option></SelectField>
      </div>
      <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
        <TextField label="Profiles" value={profile} onChange={(e) => setProfile(e.target.value)} hint="Any, or Domain,Private,Public" />
        <SelectField label="Protocol" value={protocol} onChange={(e) => setProtocol(e.target.value)}>
          {["Any", "TCP", "UDP", "ICMPv4", "ICMPv6"].map((x) => <option key={x}>{x}</option>)}
        </SelectField>
        <TextField label="Local ports" value={localPort} onChange={(e) => setLocalPort(e.target.value)} disabled={!portsOk} placeholder="3389" />
        <TextField label="Remote ports" value={remotePort} onChange={(e) => setRemotePort(e.target.value)} disabled={!portsOk} />
        <TextField label="Local addresses" value={localAddress} onChange={(e) => setLocalAddress(e.target.value)} placeholder="Any" />
        <TextField label="Remote addresses" value={remoteAddress} onChange={(e) => setRemoteAddress(e.target.value)} placeholder="10.0.0.0/8,LocalSubnet" />
      </div>
      <TextField label="Program" value={program} onChange={(e) => setProgram(e.target.value)} placeholder="%SystemRoot%\System32\svchost.exe" />
      <TextField label="Description" value={description} onChange={(e) => setDescription(e.target.value)} />
      {errors.map((e) => <p key={e} className="text-xs text-danger">{e}</p>)}
    </>
  );
  if (viaImport) {
    return (
      <Dialog open onClose={onClose} title={title} description={gpo.name}
        footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" disabled={errors.length > 0} onClick={() => setRequest(importRequest())}>Review and save…</Button></>}>
        <div className="flex flex-col gap-3">{form}</div>
      </Dialog>
    );
  }
  return (
    <GpoChangeDialog device={device} title={title} description={gpo.name} label="Save" valid={errors.length === 0}
      onClose={onClose} op={{ action: "fw_rule_set", params, subject: `${gpo.name}: ${displayName}` }} defaultName={gpo.default ? gpo.name : undefined}>
      {form}
    </GpoChangeDialog>
  );
}

interface ImportModel { versions: Versions; hasFile: boolean; rules: FwRule[]; unreadable: number }

/**
 * The firewall rules by the import route (ADR-0083 amendment 35): the rules are read from the GPO's registry policy file in a backup copy
 * and changed there, then put in with Microsoft's Import-GPO like Security Settings. It is for a domain where the usual route, the
 * NetSecurity session, does not work.
 */
function ImportRules({ device, gpo, canEdit }: { device: Device; gpo: Gpo; canEdit: boolean }) {
  const { read, model } = useEditModel<ImportModel>(device, gpo, "firewall");
  const [rule, setRule] = useState<{ r: FwRule | null } | null>(null);
  const [remove, setRemove] = useState<FwRule | null>(null);
  const m = model.data ?? null;
  return (
    <section aria-label="Rules by import" className="flex flex-col gap-2 rounded border border-line p-3">
      <h4 className="text-sm font-semibold">Rules by import</h4>
      <p className="text-xs text-muted">The rules are read from a backup of the GPO and put back with Microsoft&apos;s import. Use this if saving a rule the usual way fails on this domain.</p>
      <InlineError error={read.error ?? model.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!m && !read.data?.failure && <SkeletonTable columns={3} rows={3} />}
      {m && (
        <>
          {m.unreadable > 0 && <Alert tone="info">{m.unreadable} rule(s) are in a form this editor cannot read. They are kept as they are.</Alert>}
          <div className="flex justify-end">{canEdit && <NewButton what="rule by import" onClick={() => setRule({ r: null })} />}</div>
          {m.rules.length === 0 ? <EmptyState compact title="No firewall rules">This GPO sets none.</EmptyState> : (
            <TableWrap><table className="table-base">
              <thead><tr><th scope="col">Rule</th><th scope="col">Direction</th><th scope="col">Ports and programs</th><th scope="col"><span className="sr-only">Actions</span></th></tr></thead>
              <tbody>
                {m.rules.map((r) => (
                  <tr key={r.name}>
                    <td><span className="font-medium">{r.displayName}</span> {!r.enabled && <Badge tone="warn">disabled</Badge>}</td>
                    <td><Badge tone={r.action === "Allow" ? "ok" : "danger"}>{r.action}</Badge> {r.direction}</td>
                    <td className="break-all text-xs">{r.protocol} {dash(r.localPort)}{r.program && <div>{r.program}</div>}</td>
                    <td className="whitespace-nowrap text-right">
                      {canEdit && (<><Button size="sm" variant="ghost" onClick={() => setRule({ r })}>Change</Button><Button size="sm" variant="danger-ghost" onClick={() => setRemove(r)}>Remove</Button></>)}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table></TableWrap>
          )}
        </>
      )}
      {rule && <RuleDialog device={device} gpo={gpo} rule={rule.r} viaImport onClose={() => setRule(null)} />}
      {remove && <EditChangeDialog device={device} gpo={gpo} title={`Remove the rule ${remove.displayName}`} request={{ gpoId: gpo.id, area: "firewall", firewall: [{ name: remove.name, remove: true, fields: {} }] }} onClose={() => setRemove(null)} />}
    </section>
  );
}

const TRI = ["NotConfigured", "True", "False"];
const ACT = ["NotConfigured", "Allow", "Block"];

function ProfileDialog({ device, gpo, profile, onClose }: { device: Device; gpo: Gpo; profile: FwProfile; onClose: () => void }) {
  const [enabled, setEnabled] = useState(profile.enabled || "NotConfigured");
  const [inbound, setInbound] = useState(profile.defaultInbound || "NotConfigured");
  const [outbound, setOutbound] = useState(profile.defaultOutbound || "NotConfigured");
  const [logBlocked, setLogBlocked] = useState(profile.logBlocked || "NotConfigured");
  const [logAllowed, setLogAllowed] = useState(profile.logAllowed || "NotConfigured");
  return (
    <GpoChangeDialog device={device} title={`${profile.name} profile`} description={gpo.name} label="Save" onClose={onClose}
      op={{ action: "fw_profile_set", params: { id: gpo.id, profileName: profile.name, enabled, inbound, outbound, logAllowed, logBlocked, ...expect(gpo) }, subject: `${gpo.name}: ${profile.name} profile` }}
      defaultName={gpo.default ? gpo.name : undefined}>
      <SelectField label="Firewall state" value={enabled} onChange={(e) => setEnabled(e.target.value)}>{TRI.map((x) => <option key={x} value={x}>{x === "True" ? "On" : x === "False" ? "Off" : "Not configured"}</option>)}</SelectField>
      <SelectField label="Inbound connections" value={inbound} onChange={(e) => setInbound(e.target.value)}>{ACT.map((x) => <option key={x} value={x}>{x === "Allow" ? "Allow" : x === "Block" ? "Block (default)" : "Not configured"}</option>)}</SelectField>
      <SelectField label="Outbound connections" value={outbound} onChange={(e) => setOutbound(e.target.value)}>{ACT.map((x) => <option key={x} value={x}>{x === "Allow" ? "Allow (default)" : x === "Block" ? "Block" : "Not configured"}</option>)}</SelectField>
      <SelectField label="Log dropped packets" value={logBlocked} onChange={(e) => setLogBlocked(e.target.value)}>{TRI.map((x) => <option key={x} value={x}>{x === "True" ? "Yes" : x === "False" ? "No" : "Not configured"}</option>)}</SelectField>
      <SelectField label="Log successful connections" value={logAllowed} onChange={(e) => setLogAllowed(e.target.value)}>{TRI.map((x) => <option key={x} value={x}>{x === "True" ? "Yes" : x === "False" ? "No" : "Not configured"}</option>)}</SelectField>
    </GpoChangeDialog>
  );
}

/**
 * Windows Defender Firewall with Advanced Security in a GPO (ADR-0083 section 4): its rules and its three profiles. Changes use
 * Microsoft's own GPO session for the firewall (the GPO is loaded once and saved once), so nothing is written by EasyRMM itself.
 */
export function FirewallPanel({ device, gpo, canEdit }: { device: Device; gpo: Gpo; canEdit: boolean }) {
  const read = useWinmodRead<FwList>(device.id, `${MODULE}.fw_list`, { id: gpo.id });
  const [rule, setRule] = useState<{ r: FwRule | null } | null>(null);
  const [remove, setRemove] = useState<FwRule | null>(null);
  const [profile, setProfile] = useState<FwProfile | null>(null);
  const [match, setMatch] = useState("");
  const [byImport, setByImport] = useState(false);
  const d = read.data?.data ?? null;
  const rules = (d?.rules ?? []).filter((r) => match.trim() === "" || `${r.displayName} ${r.group} ${r.localPort} ${r.program}`.toLowerCase().includes(match.trim().toLowerCase()));
  return (
    <div className="flex flex-col gap-4">
      <InlineError error={read.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!d && !read.data?.failure && <SkeletonTable columns={4} rows={5} />}
      {d && (
        <>
          <section aria-label="Profiles">
            <h4 className="mb-1 text-sm font-semibold">Profiles</h4>
            <TableWrap><table className="table-base">
              <thead><tr><th scope="col">Profile</th><th scope="col">State</th><th scope="col">Inbound</th><th scope="col">Outbound</th><th scope="col"><span className="sr-only">Actions</span></th></tr></thead>
              <tbody>
                {d.profiles.map((p) => (
                  <tr key={p.name}>
                    <td className="font-medium">{p.name}</td><td>{p.enabled}</td><td>{p.defaultInbound}</td><td>{p.defaultOutbound}</td>
                    <td className="text-right">{canEdit && <Button size="sm" variant="ghost" onClick={() => setProfile(p)}>Change</Button>}</td>
                  </tr>
                ))}
              </tbody>
            </table></TableWrap>
          </section>
          <section aria-label="Rules">
            <div className="mb-2 flex flex-wrap items-end justify-between gap-2">
              <h4 className="text-sm font-semibold">Rules ({d.rules.length}{d.truncated ? "+" : ""})</h4>
              <div className="flex items-end gap-2">
                <TextField label="Find a rule" value={match} onChange={(e) => setMatch(e.target.value)} />
                {canEdit && <NewButton what="firewall rule" onClick={() => setRule({ r: null })} />}
              </div>
            </div>
            {d.rules.length === 0 ? <EmptyState compact title="No firewall rules">This GPO sets none.</EmptyState> : (
              <TableWrap><table className="table-base">
                <thead><tr><th scope="col">Rule</th><th scope="col">Direction</th><th scope="col">Ports and programs</th><th scope="col"><span className="sr-only">Actions</span></th></tr></thead>
                <tbody>
                  {rules.map((r) => (
                    <tr key={r.name} onDoubleClick={canEdit ? () => setRule({ r }) : undefined}>
                      <td><span className="font-medium">{r.displayName}</span> {!r.enabled && <Badge tone="warn">disabled</Badge>}<div className="text-xs text-muted">{r.group || r.profile}</div></td>
                      <td><Badge tone={r.action === "Allow" ? "ok" : "danger"}>{r.action}</Badge> {r.direction}</td>
                      <td className="break-all text-xs">{r.protocol} {dash(r.localPort)}{r.program && <div>{r.program}</div>}</td>
                      <td className="whitespace-nowrap text-right">
                        {canEdit && (<><Button size="sm" variant="ghost" onClick={() => setRule({ r })}>Change</Button><Button size="sm" variant="danger-ghost" onClick={() => setRemove(r)}>Remove</Button></>)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table></TableWrap>
            )}
          </section>
        </>
      )}
      {canEdit && (
        <div>
          <Button size="sm" variant="ghost" aria-expanded={byImport} onClick={() => setByImport((v) => !v)}>{byImport ? "Hide rules by import" : "Rules by import…"}</Button>
        </div>
      )}
      {byImport && <ImportRules device={device} gpo={gpo} canEdit={canEdit} />}
      {rule && <RuleDialog device={device} gpo={gpo} rule={rule.r} onClose={() => setRule(null)} />}
      {profile && <ProfileDialog device={device} gpo={gpo} profile={profile} onClose={() => setProfile(null)} />}
      {remove && (
        <GpoChangeDialog device={device} title={`Remove the rule ${remove.displayName}`} description={gpo.name} label="Remove" danger onClose={() => setRemove(null)}
          op={{ action: "fw_rule_remove", params: { id: gpo.id, ruleName: remove.name, ...expect(gpo) }, subject: `${gpo.name}: ${remove.displayName}` }} defaultName={gpo.default ? gpo.name : undefined}>
          <p className="text-sm">The rule is taken out of this GPO. Computers stop receiving it the next time they refresh. A backup is kept first.</p>
        </GpoChangeDialog>
      )}
    </div>
  );
}
