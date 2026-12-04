import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, Badge, Button, EmptyState, InlineError, SelectField, Segmented, TableWrap, TextField } from "../../../../../components/ui";
import { SkeletonTable } from "../../skeletons";
import { failureText, useWinmodRead } from "../../winmod";
import { GpoChangeDialog } from "./GpoChange";
import { MODULE } from "./gpoText";
import type { Gpo } from "./types";

export interface NrptRule {
  name: string; displayName: string; comment: string; namespace: string; nameServers: string; dnssec: boolean; dnssecValidation: boolean; directAccess: boolean;
}
export interface IpsecRule {
  name: string; displayName: string; description: string; enabled: boolean; profile: string; mode: string; inbound: string; outbound: string;
  protocol: string; localPort: string; remotePort: string; localAddress: string; remoteAddress: string;
}

const expect = (g: Gpo) => ({ expectComputerVersion: g.computer.directory, expectUserVersion: g.user.directory });
const dflt = (g: Gpo) => (g.default ? g.name : undefined);
const dash = (v: string | number) => (v === "" || v === -1 ? "—" : String(v));

const NAMESPACE_ITEM = "(\\.|\\.?[A-Za-z0-9_-]+(\\.[A-Za-z0-9_-]+)*|[0-9A-Fa-f:.]{2,45}\\/\\d{1,3})";
const NAMESPACES = new RegExp(`^${NAMESPACE_ITEM}(,${NAMESPACE_ITEM})*$`);
const SERVERS = /^[0-9A-Fa-f:.]{2,45}(,[0-9A-Fa-f:.]{2,45}){0,9}$/;
const ADDRS = /^(Any|LocalSubnet|DNS|DHCP|WINS|DefaultGateway|Internet|Intranet|IntranetRemoteAccess|PlayToDevice|[0-9A-Fa-f:.]{2,45}(\/\d{1,3})?(-[0-9A-Fa-f:.]{2,45})?)(,(Any|LocalSubnet|DNS|DHCP|WINS|DefaultGateway|Internet|Intranet|IntranetRemoteAccess|PlayToDevice|[0-9A-Fa-f:.]{2,45}(\/\d{1,3})?(-[0-9A-Fa-f:.]{2,45})?)){0,19}$/;

function NrptDialog({ device, gpo, rule, onClose }: { device: Device; gpo: Gpo; rule: NrptRule | null; onClose: () => void }) {
  const [namespace, setNamespace] = useState(rule?.namespace ?? "");
  const [servers, setServers] = useState(rule?.nameServers ?? "");
  const [comment, setComment] = useState(rule?.comment ?? "");
  const [dnssec, setDnssec] = useState(rule?.dnssec ?? false);
  const [validation, setValidation] = useState(rule?.dnssecValidation ?? false);
  const errors = [
    !NAMESPACES.test(namespace.replace(/\s/g, "")) ? "Namespaces are domain suffixes such as .corp.example, a name, a subnet such as 10.1.0.0/16, or a dot for everything, separated by commas." : "",
    servers && !SERVERS.test(servers.replace(/\s/g, "")) ? "Name servers are IP addresses separated by commas." : "",
    !servers && !dnssec ? "Give the name servers this namespace goes to." : "",
  ].filter(Boolean);
  const params: Record<string, unknown> = {
    id: gpo.id, ...(rule ? { ruleName: rule.name } : {}), namespace: namespace.replace(/\s/g, ""), ...(servers ? { nameServers: servers.replace(/\s/g, "") } : {}),
    comment, dnssec, dnssecValidation: validation, ...expect(gpo),
  };
  return (
    <GpoChangeDialog device={device} title={rule ? "Change a name resolution rule" : "Add a name resolution rule"} description={gpo.name} label="Save" valid={errors.length === 0}
      onClose={onClose} op={{ action: "nrpt_set", params, subject: `${gpo.name}: ${namespace}` }} defaultName={dflt(gpo)}>
      <TextField label="Namespaces" value={namespace} onChange={(e) => setNamespace(e.target.value)} placeholder=".corp.example" required />
      <TextField label="Name servers" value={servers} onChange={(e) => setServers(e.target.value)} placeholder="10.0.0.2,10.0.0.3" />
      <TextField label="Comment" value={comment} onChange={(e) => setComment(e.target.value)} />
      <label className="flex items-center gap-2 text-sm"><input type="checkbox" checked={dnssec} onChange={(e) => setDnssec(e.target.checked)} /> Sign and check answers with DNSSEC</label>
      <label className="flex items-center gap-2 text-sm"><input type="checkbox" checked={validation} onChange={(e) => setValidation(e.target.checked)} /> Require DNSSEC validation</label>
      {errors.map((e) => <p key={e} className="text-xs text-danger">{e}</p>)}
    </GpoChangeDialog>
  );
}

function NrptSection({ device, gpo, canEdit }: { device: Device; gpo: Gpo; canEdit: boolean }) {
  const read = useWinmodRead<{ gpoId: string; rules: NrptRule[]; truncated: boolean }>(device.id, `${MODULE}.nrpt_list`, { id: gpo.id });
  const [edit, setEdit] = useState<{ r: NrptRule | null } | null>(null);
  const [remove, setRemove] = useState<NrptRule | null>(null);
  const d = read.data?.data ?? null;
  return (
    <div className="flex flex-col gap-3">
      <InlineError error={read.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!d && !read.data?.failure && <SkeletonTable columns={3} rows={3} />}
      {d && (
        <>
          {canEdit && <div className="flex justify-end"><Button size="sm" onClick={() => setEdit({ r: null })}>Add a rule…</Button></div>}
          {d.rules.length === 0 ? <EmptyState compact title="No name resolution rules">This GPO sets none.</EmptyState> : (
            <TableWrap><table className="table-base">
              <thead><tr><th scope="col">Namespace</th><th scope="col">Name servers</th><th scope="col"><span className="sr-only">Actions</span></th></tr></thead>
              <tbody>
                {d.rules.map((r) => (
                  <tr key={r.name}>
                    <td className="break-all font-medium">{r.namespace}{r.comment && <div className="text-xs font-normal text-muted">{r.comment}</div>}</td>
                    <td className="break-all text-xs">{dash(r.nameServers)} {r.dnssec && <Badge tone="info">DNSSEC</Badge>} {r.directAccess && <Badge>DirectAccess</Badge>}</td>
                    <td className="whitespace-nowrap text-right">
                      {canEdit && (<><Button size="sm" variant="ghost" onClick={() => setEdit({ r })}>Change</Button><Button size="sm" variant="danger-ghost" onClick={() => setRemove(r)}>Remove</Button></>)}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table></TableWrap>
          )}
        </>
      )}
      {edit && <NrptDialog device={device} gpo={gpo} rule={edit.r} onClose={() => setEdit(null)} />}
      {remove && (
        <GpoChangeDialog device={device} title="Remove a name resolution rule" description={gpo.name} label="Remove" danger onClose={() => setRemove(null)}
          op={{ action: "nrpt_remove", params: { id: gpo.id, ruleName: remove.name, ...expect(gpo) }, subject: `${gpo.name}: ${remove.namespace}` }} defaultName={dflt(gpo)}>
          <p className="text-sm">The rule for {remove.namespace} is taken out of this GPO. A backup is kept first.</p>
        </GpoChangeDialog>
      )}
    </div>
  );
}

function IpsecDialog({ device, gpo, rule, onClose }: { device: Device; gpo: Gpo; rule: IpsecRule | null; onClose: () => void }) {
  const [displayName, setName] = useState(rule?.displayName ?? "");
  const [description, setDescription] = useState(rule?.description ?? "");
  const [enabled, setEnabled] = useState(rule?.enabled ?? true);
  const [inbound, setInbound] = useState(rule?.inbound || "Request");
  const [outbound, setOutbound] = useState(rule?.outbound || "Request");
  const [auth, setAuth] = useState(rule ? "" : "KerberosComputer");
  const [localAddress, setLocalAddress] = useState(rule?.localAddress ?? "");
  const [remoteAddress, setRemoteAddress] = useState(rule?.remoteAddress ?? "");
  const [all, setAll] = useState(false);
  const requires = inbound === "Require" || outbound === "Require";
  const scoped = (v: string) => v !== "" && v !== "Any";
  const mustConfirm = requires && !scoped(remoteAddress) && !scoped(localAddress);
  const errors = [
    displayName.trim() === "" ? "Give the rule a name." : "",
    localAddress && !ADDRS.test(localAddress) ? "Addresses, ranges, subnets such as 10.0.0.0/8, or LocalSubnet, separated by commas." : "",
    remoteAddress && !ADDRS.test(remoteAddress) ? "Addresses, ranges, subnets such as 10.0.0.0/8, or LocalSubnet, separated by commas." : "",
    mustConfirm && !all ? "Requiring authentication for all traffic can cut computers off. Name the addresses it covers, or confirm below." : "",
  ].filter(Boolean);
  const params: Record<string, unknown> = {
    id: gpo.id, ...(rule ? { ruleName: rule.name } : {}), displayName: displayName.trim(), description, enabled, mode: "Transport", inbound, outbound,
    ...(localAddress ? { localAddress } : {}), ...(remoteAddress ? { remoteAddress } : {}), ...(auth ? { auth } : {}), ...(mustConfirm && all ? { acknowledgeAllTraffic: true } : {}), ...expect(gpo),
  };
  return (
    <GpoChangeDialog device={device} title={rule ? `Change the rule ${rule.displayName}` : "Add a connection security rule"} description={gpo.name} label="Save" valid={errors.length === 0}
      onClose={onClose} op={{ action: "ipsec_set", params, subject: `${gpo.name}: ${displayName}` }} defaultName={dflt(gpo)}>
      <TextField label="Name" value={displayName} onChange={(e) => setName(e.target.value)} required />
      <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
        <SelectField label="Inbound traffic" value={inbound} onChange={(e) => setInbound(e.target.value)}><option>None</option><option>Request</option><option>Require</option></SelectField>
        <SelectField label="Outbound traffic" value={outbound} onChange={(e) => setOutbound(e.target.value)}><option>None</option><option>Request</option><option>Require</option></SelectField>
        <SelectField label="State" value={enabled ? "1" : "0"} onChange={(e) => setEnabled(e.target.value === "1")}><option value="1">Enabled</option><option value="0">Disabled</option></SelectField>
      </div>
      <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
        <TextField label="Local addresses" value={localAddress} onChange={(e) => setLocalAddress(e.target.value)} placeholder="Any" />
        <TextField label="Remote addresses" value={remoteAddress} onChange={(e) => setRemoteAddress(e.target.value)} placeholder="10.0.0.0/24" />
      </div>
      <SelectField label="Authentication" value={auth} onChange={(e) => setAuth(e.target.value)}>
        {rule && <option value="">Keep what the rule has</option>}
        <option value="KerberosComputer">Computer (Kerberos V5), in a new set</option>
        <option value="Default">The default</option>
      </SelectField>
      <TextField label="Description" value={description} onChange={(e) => setDescription(e.target.value)} />
      {mustConfirm && <label className="flex items-center gap-2 text-sm"><input type="checkbox" checked={all} onChange={(e) => setAll(e.target.checked)} /> This rule covers all traffic, and I know computers that cannot authenticate lose access</label>}
      {errors.map((e) => <p key={e} className="text-xs text-danger">{e}</p>)}
      <Alert tone="warn">A rule that requires authentication cuts off a computer that cannot authenticate. Start with Request, check the result, then change to Require.</Alert>
    </GpoChangeDialog>
  );
}

function IpsecSection({ device, gpo, canEdit }: { device: Device; gpo: Gpo; canEdit: boolean }) {
  const read = useWinmodRead<{ gpoId: string; rules: IpsecRule[]; truncated: boolean }>(device.id, `${MODULE}.ipsec_list`, { id: gpo.id });
  const [edit, setEdit] = useState<{ r: IpsecRule | null } | null>(null);
  const [remove, setRemove] = useState<IpsecRule | null>(null);
  const d = read.data?.data ?? null;
  return (
    <div className="flex flex-col gap-3">
      <InlineError error={read.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!d && !read.data?.failure && <SkeletonTable columns={4} rows={3} />}
      {d && (
        <>
          {canEdit && <div className="flex justify-end"><Button size="sm" onClick={() => setEdit({ r: null })}>Add a rule…</Button></div>}
          {d.rules.length === 0 ? <EmptyState compact title="No connection security rules">This GPO sets none.</EmptyState> : (
            <TableWrap><table className="table-base">
              <thead><tr><th scope="col">Rule</th><th scope="col">Authentication</th><th scope="col">Between</th><th scope="col"><span className="sr-only">Actions</span></th></tr></thead>
              <tbody>
                {d.rules.map((r) => (
                  <tr key={r.name}>
                    <td className="font-medium">{r.displayName} {!r.enabled && <Badge tone="warn">disabled</Badge>}</td>
                    <td className="text-xs">In: {r.inbound}, out: {r.outbound}</td>
                    <td className="break-all text-xs">{dash(r.localAddress)} and {dash(r.remoteAddress)}</td>
                    <td className="whitespace-nowrap text-right">
                      {canEdit && (<><Button size="sm" variant="ghost" onClick={() => setEdit({ r })}>Change</Button><Button size="sm" variant="danger-ghost" onClick={() => setRemove(r)}>Remove</Button></>)}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table></TableWrap>
          )}
        </>
      )}
      {edit && <IpsecDialog device={device} gpo={gpo} rule={edit.r} onClose={() => setEdit(null)} />}
      {remove && (
        <GpoChangeDialog device={device} title={`Remove the rule ${remove.displayName}`} description={gpo.name} label="Remove" danger onClose={() => setRemove(null)}
          op={{ action: "ipsec_remove", params: { id: gpo.id, ruleName: remove.name, ...expect(gpo) }, subject: `${gpo.name}: ${remove.displayName}` }} defaultName={dflt(gpo)}>
          <p className="text-sm">The rule is taken out of this GPO. Computers stop requiring it the next time they refresh. A backup is kept first.</p>
        </GpoChangeDialog>
      )}
    </div>
  );
}

type Sub = "nrpt" | "ipsec";

/**
 * Network policy in a GPO (ADR-0083 amendment 41): the Name Resolution Policy Table and connection security rules. Each
 * is changed through the cmdlet that names the GPO, so nothing writes SYSVOL by hand.
 */
export function NetworkPolicyPanel({ device, gpo, canEdit }: { device: Device; gpo: Gpo; canEdit: boolean }) {
  const [sub, setSub] = useState<Sub>("nrpt");
  return (
    <div className="flex flex-col gap-3">
      <Segmented label="Network policy" value={sub} onChange={setSub} options={[{ value: "nrpt", label: "Name resolution" }, { value: "ipsec", label: "Connection security" }]} />
      {sub === "nrpt" && <NrptSection device={device} gpo={gpo} canEdit={canEdit} />}
      {sub === "ipsec" && <IpsecSection device={device} gpo={gpo} canEdit={canEdit} />}
    </div>
  );
}
