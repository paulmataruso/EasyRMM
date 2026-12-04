// Network documentation (ADR-0066, slice 5): the VLANs, subnets and assigned addresses of a site or of all of an
// organization's sites, and the built-in fields of internet connections. The addresses of managed devices are shown
// from their inventory, never stored here.

import { Fragment, useState, type FormEvent, type ReactNode } from "react";
import { Link } from "react-router";
import { ChevronDown, ChevronRight, Pencil, Plus, Trash2 } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation, useList } from "../../api/hooks";
import type { Asset } from "../../api/assetTypes";
import type { InternetConnection, IpAssignment, Subnet, SubnetDevice, SubnetInput, Vlan } from "../../api/networkTypes";
import type { Site } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Badge, Button, Card, EmptyState, ErrorState, IconButton, InlineError, SelectField, Spinner, TableWrap, TextareaField, TextField } from "../../components/ui";
import { formatDate } from "../../lib/format";

const REFRESH = ["/organizations", "/subnets", "/audit"];

interface Scope {
  organizationId: string;
  /** Set on a site's own page; absent at the organization, where every site is shown. */
  siteId?: string;
  /** The sites the viewer may change documentation at, in name order. */
  manageSites: Site[];
  showSite: boolean;
}

const q = (s: Scope) => (s.siteId ? { siteId: s.siteId } : undefined);
const lines = (text: string): string[] => text.split(/[\s,;]+/).filter(Boolean);
const orNull = (s: string): string | null => (s.trim() ? s.trim() : null);
const kbps = (n: number | null): string => (n === null ? "—" : n >= 1000 ? `${n / 1000} Mbit/s` : `${n} kbit/s`);

function SiteSelect({ scope, value, onChange, error }: { scope: Scope; value: string; onChange: (v: string) => void; error?: string | null }) {
  if (scope.manageSites.length === 1) return null;
  return (
    <SelectField label="Site" value={value} onChange={(e) => onChange(e.target.value)} error={error}>
      {scope.manageSites.map((s) => (
        <option key={s.id} value={s.id}>
          {s.name}
        </option>
      ))}
    </SelectField>
  );
}

function DeleteDialog({ what, open, onClose, onConfirm, loading, error, children }: { what: string; open: boolean; onClose: () => void; onConfirm: () => void; loading: boolean; error: unknown; children: ReactNode }) {
  return (
    <ConfirmDialog open={open} onClose={onClose} onConfirm={onConfirm} title={`Delete ${what}`} confirmLabel={`Delete ${what}`} tone="danger" loading={loading} error={error}>
      {children}
    </ConfirmDialog>
  );
}

function Actions({ manage, label, onEdit, onDelete }: { manage: boolean; label: string; onEdit: () => void; onDelete: () => void }) {
  if (!manage) return null;
  return (
    <span className="flex justify-end gap-1">
      <IconButton label={`Edit ${label}`} onClick={onEdit}>
        <Pencil className="size-4" aria-hidden />
      </IconButton>
      <IconButton label={`Delete ${label}`} onClick={onDelete}>
        <Trash2 className="size-4" aria-hidden />
      </IconButton>
    </span>
  );
}

const th = "px-3 py-2 text-left text-xs font-medium uppercase tracking-wide text-muted";
const td = "px-3 py-2 align-top";

// --- VLANs -------------------------------------------------------------------------------------------------------------

function VlanDialog({ scope, vlan, onClose }: { scope: Scope; vlan: Vlan | null | undefined; onClose: () => void }) {
  const toast = useToast();
  const [site, setSite] = useState(vlan?.siteId ?? scope.siteId ?? scope.manageSites[0]?.id ?? "");
  const [number, setNumber] = useState(vlan ? String(vlan.number) : "");
  const [name, setName] = useState(vlan?.name ?? "");
  const [notes, setNotes] = useState(vlan?.notes ?? "");
  const save = useApiMutation(
    () => {
      const body = { siteId: site, number: Number(number), name, notes };
      return vlan ? api.put(`/vlans/${vlan.id}`, body) : api.post(`/organizations/${scope.organizationId}/vlans`, body);
    },
    { invalidate: REFRESH, onSuccess: () => { toast.success("VLAN saved."); onClose(); } },
  );
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate();
  };
  return (
    <Dialog open onClose={onClose} title={vlan ? "Edit VLAN" : "Add a VLAN"} footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" type="submit" form="vlan-form" loading={save.isPending}>Save</Button></>}>
      <form id="vlan-form" onSubmit={submit} className="flex flex-col gap-3">
        {!vlan && <SiteSelect scope={scope} value={site} onChange={setSite} />}
        <TextField label="VLAN number" inputMode="numeric" required value={number} onChange={(e) => setNumber(e.target.value)} hint="From 1 to 4094." error={fieldError(save.error, "number")} />
        <TextField label="Name" required value={name} onChange={(e) => setName(e.target.value)} error={fieldError(save.error, "name")} />
        <TextareaField label="Notes" rows={3} value={notes} onChange={(e) => setNotes(e.target.value)} error={fieldError(save.error, "notes")} />
        <InlineError error={save.error} fields={["number", "name", "notes"]} />
      </form>
    </Dialog>
  );
}

function VlansCard({ scope }: { scope: Scope }) {
  const toast = useToast();
  const list = useList<Vlan>(`/organizations/${scope.organizationId}/vlans`, q(scope));
  const [form, setForm] = useState<Vlan | null | undefined>(undefined);
  const [deleting, setDeleting] = useState<Vlan | null>(null);
  const remove = useApiMutation((v: Vlan) => api.del(`/vlans/${v.id}`), {
    invalidate: REFRESH,
    onSuccess: () => { toast.success("VLAN deleted."); setDeleting(null); },
  });
  const canAdd = scope.manageSites.length > 0;
  return (
    <Card title="VLANs" actions={canAdd && <Button size="sm" variant="primary" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setForm(null)}>Add a VLAN</Button>}>
      {list.isPending ? <Spinner /> : list.isError ? <ErrorState error={list.error} onRetry={() => void list.refetch()} compact /> : list.items.length === 0 ? (
        <EmptyState compact title="No VLANs documented">Record each VLAN's number and what it is for.</EmptyState>
      ) : (
        <TableWrap>
          <table className="w-full text-sm" aria-label="VLANs">
            <thead><tr><th className={th}>VLAN</th><th className={th}>Name</th>{scope.showSite && <th className={th}>Site</th>}<th className={th}>Notes</th><th className={th}><span className="sr-only">Actions</span></th></tr></thead>
            <tbody className="divide-y divide-line">
              {list.items.map((v) => (
                <tr key={v.id}>
                  <td className={td}>{v.number}</td><td className={td}>{v.name}</td>{scope.showSite && <td className={td}>{v.siteName}</td>}
                  <td className={`${td} whitespace-pre-wrap`}>{v.notes}</td>
                  <td className={td}><Actions manage={v.canManage} label={`VLAN ${v.number}`} onEdit={() => setForm(v)} onDelete={() => setDeleting(v)} /></td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {form !== undefined && <VlanDialog scope={scope} vlan={form} onClose={() => setForm(undefined)} />}
      <DeleteDialog what="VLAN" open={deleting !== null} onClose={() => { setDeleting(null); remove.reset(); }} onConfirm={() => deleting && remove.mutate(deleting)} loading={remove.isPending} error={remove.error}>
        <p>Delete VLAN {deleting?.number}? Subnets that name it are kept, without a VLAN.</p>
      </DeleteDialog>
    </Card>
  );
}

// --- Subnets ----------------------------------------------------------------------------------------------------------

function SubnetDialog({ scope, subnet, onClose }: { scope: Scope; subnet: Subnet | null | undefined; onClose: () => void }) {
  const toast = useToast();
  const [site, setSite] = useState(subnet?.siteId ?? scope.siteId ?? scope.manageSites[0]?.id ?? "");
  const [cidr, setCidr] = useState(subnet?.cidr ?? "");
  const [name, setName] = useState(subnet?.name ?? "");
  const [vlan, setVlan] = useState(subnet?.vlanId ?? "");
  const [gateway, setGateway] = useState(subnet?.gateway ?? "");
  const [dns, setDns] = useState((subnet?.dnsServers ?? []).join(", "));
  const [addressing, setAddressing] = useState<"static" | "dhcp">(subnet?.addressing ?? "static");
  const [start, setStart] = useState(subnet?.dhcpRangeStart ?? "");
  const [end, setEnd] = useState(subnet?.dhcpRangeEnd ?? "");
  const [serverAsset, setServerAsset] = useState(subnet?.dhcpServerAssetId ?? "");
  const [serverNote, setServerNote] = useState(subnet?.dhcpServerNote ?? "");
  const [notes, setNotes] = useState(subnet?.notes ?? "");
  const vlans = useList<Vlan>(`/organizations/${scope.organizationId}/vlans`, { siteId: site });
  const assets = useApi<{ items: Asset[] }>(`/organizations/${scope.organizationId}/assets`, { siteId: site, limit: 200 });
  const save = useApiMutation(
    () => {
      const body: SubnetInput = {
        siteId: site, cidr, name, vlanId: vlan || null, gateway: orNull(gateway), dnsServers: lines(dns), addressing,
        dhcpRangeStart: addressing === "dhcp" ? orNull(start) : null, dhcpRangeEnd: addressing === "dhcp" ? orNull(end) : null,
        dhcpServerAssetId: addressing === "dhcp" && serverAsset ? serverAsset : null, dhcpServerNote: addressing === "dhcp" ? serverNote : "", notes,
      };
      return subnet ? api.put(`/subnets/${subnet.id}`, body) : api.post(`/organizations/${scope.organizationId}/subnets`, body);
    },
    { invalidate: REFRESH, onSuccess: () => { toast.success("Subnet saved."); onClose(); } },
  );
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate();
  };
  const err = (f: string) => fieldError(save.error, f);
  return (
    <Dialog open onClose={onClose} size="lg" title={subnet ? "Edit subnet" : "Add a subnet"} footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" type="submit" form="subnet-form" loading={save.isPending}>Save</Button></>}>
      <form id="subnet-form" onSubmit={submit} className="grid grid-cols-1 gap-3 md:grid-cols-2">
        {!subnet && <SiteSelect scope={scope} value={site} onChange={(v) => { setSite(v); setVlan(""); setServerAsset(""); }} />}
        <TextField label="Network" required value={cidr} onChange={(e) => setCidr(e.target.value)} hint="Such as 192.168.10.0/24." error={err("cidr")} />
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} error={err("name")} />
        <SelectField label="VLAN" value={vlan} onChange={(e) => setVlan(e.target.value)} error={err("reference")}>
          <option value="">None</option>
          {vlans.items.map((v) => <option key={v.id} value={v.id}>{v.number} {v.name}</option>)}
        </SelectField>
        <TextField label="Gateway" value={gateway} onChange={(e) => setGateway(e.target.value)} error={err("gateway")} />
        <TextField label="DNS servers" value={dns} onChange={(e) => setDns(e.target.value)} hint="Separated by commas, up to 8." error={err("dnsServers")} />
        <SelectField label="Addresses are given" value={addressing} onChange={(e) => setAddressing(e.target.value as "static" | "dhcp")} error={err("addressing")}>
          <option value="static">By hand (static)</option>
          <option value="dhcp">By DHCP</option>
        </SelectField>
        {addressing === "dhcp" && (
          <>
            <TextField label="DHCP range starts" value={start} onChange={(e) => setStart(e.target.value)} error={err("dhcpRangeStart")} />
            <TextField label="DHCP range ends" value={end} onChange={(e) => setEnd(e.target.value)} error={err("dhcpRangeEnd")} />
            <SelectField label="DHCP server (an asset)" value={serverAsset} onChange={(e) => setServerAsset(e.target.value)}>
              <option value="">Not an asset</option>
              {(assets.data?.items ?? []).map((a) => <option key={a.id} value={a.id}>{a.name || a.kind}</option>)}
            </SelectField>
            <TextField label="Or the DHCP server in words" value={serverNote} onChange={(e) => setServerNote(e.target.value)} error={err("dhcpServerNote")} />
          </>
        )}
        <TextareaField className="md:col-span-2" label="Notes" rows={3} value={notes} onChange={(e) => setNotes(e.target.value)} error={err("notes")} />
        <div className="md:col-span-2"><InlineError error={save.error} fields={["cidr", "name", "reference", "gateway", "dnsServers", "addressing", "dhcpRangeStart", "dhcpRangeEnd", "dhcpServerNote", "notes"]} /></div>
      </form>
    </Dialog>
  );
}

/** The managed devices with an address in the subnet, from their inventory, and the addresses assigned by hand. */
function SubnetDetail({ subnet }: { subnet: Subnet }) {
  const devices = useList<SubnetDevice>(`/subnets/${subnet.id}/devices`);
  return (
    <div className="flex flex-col gap-2 bg-surface-2 px-3 py-3 text-sm">
      <p className="text-xs text-muted">Managed devices with an address here, from their last report. Nothing is copied, so this is always what the devices say.</p>
      {devices.isPending ? <Spinner /> : devices.isError ? <ErrorState error={devices.error} compact /> : devices.items.length === 0 ? (
        <p className="text-muted">No managed device reports an address in this subnet.</p>
      ) : (
        <ul className="flex flex-col gap-1" aria-label={`Devices in ${subnet.cidr}`}>
          {devices.items.map((d) => (
            <li key={`${d.deviceId}-${d.interface}`}>
              <Link className="font-medium text-accent hover:underline" to={`/devices/${d.deviceId}`}>{d.name}</Link> {d.interface}: {d.addresses.join(", ")}
              {d.gateways.length > 0 && <span className="text-muted"> · gateway {d.gateways.join(", ")}</span>}
              {d.dnsServers.length > 0 && <span className="text-muted"> · DNS {d.dnsServers.join(", ")}</span>}
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

function SubnetsCard({ scope }: { scope: Scope }) {
  const toast = useToast();
  const list = useList<Subnet>(`/organizations/${scope.organizationId}/subnets`, q(scope));
  const [form, setForm] = useState<Subnet | null | undefined>(undefined);
  const [deleting, setDeleting] = useState<Subnet | null>(null);
  const [open, setOpen] = useState<string | null>(null);
  const remove = useApiMutation((s: Subnet) => api.del(`/subnets/${s.id}`), {
    invalidate: REFRESH,
    onSuccess: () => { toast.success("Subnet deleted."); setDeleting(null); },
  });
  return (
    <Card title="Subnets" actions={scope.manageSites.length > 0 && <Button size="sm" variant="primary" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setForm(null)}>Add a subnet</Button>}>
      {list.isPending ? <Spinner /> : list.isError ? <ErrorState error={list.error} onRetry={() => void list.refetch()} compact /> : list.items.length === 0 ? (
        <EmptyState compact title="No subnets documented">Record each network with its gateway, DNS servers and how addresses are given.</EmptyState>
      ) : (
        <TableWrap>
          <table className="w-full text-sm" aria-label="Subnets">
            <thead><tr><th className={th}><span className="sr-only">Devices</span></th><th className={th}>Network</th><th className={th}>Name</th>{scope.showSite && <th className={th}>Site</th>}<th className={th}>VLAN</th><th className={th}>Gateway</th><th className={th}>Addresses</th><th className={th}><span className="sr-only">Actions</span></th></tr></thead>
            <tbody className="divide-y divide-line">
              {list.items.map((s) => (
                <Fragment key={s.id}>
                  <tr>
                    <td className={td}>
                      <IconButton label={`${open === s.id ? "Hide" : "Show"} devices in ${s.cidr}`} onClick={() => setOpen(open === s.id ? null : s.id)} aria-expanded={open === s.id}>
                        {open === s.id ? <ChevronDown className="size-4" aria-hidden /> : <ChevronRight className="size-4" aria-hidden />}
                      </IconButton>
                    </td>
                    <td className={`${td} font-mono`}>{s.cidr}</td><td className={td}>{s.name}</td>{scope.showSite && <td className={td}>{s.siteName}</td>}
                    <td className={td}>{s.vlanNumber !== null ? `${s.vlanNumber} ${s.vlanName ?? ""}` : "—"}</td>
                    <td className={`${td} font-mono`}>{s.gateway ?? "—"}</td>
                    <td className={td}>
                      {s.addressing === "dhcp" ? <Badge tone="info">DHCP{s.dhcpRangeStart ? ` ${s.dhcpRangeStart} to ${s.dhcpRangeEnd}` : ""}</Badge> : <Badge>Static</Badge>}
                      {s.addressing === "dhcp" && (s.dhcpServerAssetName || s.dhcpServerNote) && <span className="block text-xs text-muted">Server: {s.dhcpServerAssetName || s.dhcpServerNote}</span>}
                      {s.assigned > 0 && <span className="block text-xs text-muted">{s.assigned} assigned below</span>}
                    </td>
                    <td className={td}><Actions manage={s.canManage} label={s.cidr} onEdit={() => setForm(s)} onDelete={() => setDeleting(s)} /></td>
                  </tr>
                  {open === s.id && <tr><td colSpan={scope.showSite ? 8 : 7} className="p-0"><SubnetDetail subnet={s} /></td></tr>}
                </Fragment>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {form !== undefined && <SubnetDialog scope={scope} subnet={form} onClose={() => setForm(undefined)} />}
      <DeleteDialog what="subnet" open={deleting !== null} onClose={() => { setDeleting(null); remove.reset(); }} onConfirm={() => deleting && remove.mutate(deleting)} loading={remove.isPending} error={remove.error}>
        <p>Delete {deleting?.cidr}{deleting && deleting.assigned > 0 ? `, and the ${deleting.assigned} addresses assigned in it` : ""}?</p>
      </DeleteDialog>
    </Card>
  );
}

// --- Assigned addresses ----------------------------------------------------------------------------------------------

function AssignmentDialog({ scope, subnets, item, onClose }: { scope: Scope; subnets: Subnet[]; item: IpAssignment | null | undefined; onClose: () => void }) {
  const toast = useToast();
  const [subnet, setSubnet] = useState(item?.subnetId ?? subnets[0]?.id ?? "");
  const [address, setAddress] = useState(item?.address ?? "");
  const [kind, setKind] = useState<"static" | "reserved">(item?.kind ?? "static");
  const [asset, setAsset] = useState(item?.assetId ?? "");
  const [description, setDescription] = useState(item?.description ?? "");
  const [notes, setNotes] = useState(item?.notes ?? "");
  const chosen = subnets.find((s) => s.id === subnet);
  const assets = useApi<{ items: Asset[] }>(chosen ? `/organizations/${scope.organizationId}/assets` : null, { siteId: chosen?.siteId, limit: 200 });
  const save = useApiMutation(
    () => {
      const body = { subnetId: subnet, address, kind, assetId: asset || null, description, notes };
      return item ? api.put(`/ip-assignments/${item.id}`, body) : api.post(`/organizations/${scope.organizationId}/ip-assignments`, body);
    },
    { invalidate: REFRESH, onSuccess: () => { toast.success("Address saved."); onClose(); } },
  );
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate();
  };
  const err = (f: string) => fieldError(save.error, f);
  return (
    <Dialog open onClose={onClose} title={item ? "Edit address" : "Assign an address"} footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" type="submit" form="assignment-form" loading={save.isPending}>Save</Button></>}>
      <form id="assignment-form" onSubmit={submit} className="flex flex-col gap-3">
        {!item && (
          <SelectField label="Subnet" value={subnet} onChange={(e) => { setSubnet(e.target.value); setAsset(""); }}>
            {subnets.map((s) => <option key={s.id} value={s.id}>{s.cidr}{s.name ? ` ${s.name}` : ""}{scope.showSite ? ` (${s.siteName})` : ""}</option>)}
          </SelectField>
        )}
        <TextField label="Address" required value={address} onChange={(e) => setAddress(e.target.value)} error={err("address")} />
        <SelectField label="Kind" value={kind} onChange={(e) => setKind(e.target.value as "static" | "reserved")}>
          <option value="static">Static: set on the device</option>
          <option value="reserved">Reserved: held for it</option>
        </SelectField>
        <SelectField label="Asset" value={asset} onChange={(e) => setAsset(e.target.value)} error={err("reference")}>
          <option value="">None, described below</option>
          {(assets.data?.items ?? []).map((a) => <option key={a.id} value={a.id}>{a.name || a.kind}</option>)}
        </SelectField>
        <TextField label="What has it" value={description} onChange={(e) => setDescription(e.target.value)} hint="Needed when no asset is chosen." error={err("description")} />
        <TextareaField label="Notes" rows={2} value={notes} onChange={(e) => setNotes(e.target.value)} error={err("notes")} />
        <InlineError error={save.error} fields={["address", "kind", "reference", "description", "notes"]} />
      </form>
    </Dialog>
  );
}

function AssignmentsCard({ scope }: { scope: Scope }) {
  const toast = useToast();
  const list = useList<IpAssignment>(`/organizations/${scope.organizationId}/ip-assignments`, q(scope));
  const subnets = useList<Subnet>(`/organizations/${scope.organizationId}/subnets`, q(scope));
  const manageable = subnets.items.filter((s) => s.canManage);
  const [form, setForm] = useState<IpAssignment | null | undefined>(undefined);
  const [deleting, setDeleting] = useState<IpAssignment | null>(null);
  const remove = useApiMutation((p: IpAssignment) => api.del(`/ip-assignments/${p.id}`), {
    invalidate: REFRESH,
    onSuccess: () => { toast.success("Address released."); setDeleting(null); },
  });
  return (
    <Card title="Assigned addresses" actions={manageable.length > 0 && <Button size="sm" variant="primary" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setForm(null)}>Assign an address</Button>}>
      {list.isPending ? <Spinner /> : list.isError ? <ErrorState error={list.error} onRetry={() => void list.refetch()} compact /> : list.items.length === 0 ? (
        <EmptyState compact title="No addresses assigned">Record the static and reserved addresses of printers, servers and network devices.</EmptyState>
      ) : (
        <TableWrap>
          <table className="w-full text-sm" aria-label="Assigned addresses">
            <thead><tr><th className={th}>Address</th><th className={th}>Kind</th><th className={th}>Held by</th><th className={th}>Subnet</th><th className={th}><span className="sr-only">Actions</span></th></tr></thead>
            <tbody className="divide-y divide-line">
              {list.items.map((p) => (
                <tr key={p.id}>
                  <td className={`${td} font-mono`}>{p.address}</td>
                  <td className={td}><Badge tone={p.kind === "reserved" ? "info" : "neutral"}>{p.kind === "reserved" ? "Reserved" : "Static"}</Badge></td>
                  <td className={td}>{p.assetName || p.description || "—"}{p.assetName && p.description ? <span className="block text-xs text-muted">{p.description}</span> : null}</td>
                  <td className={`${td} font-mono`}>{p.subnetCidr}</td>
                  <td className={td}><Actions manage={p.canManage} label={p.address} onEdit={() => setForm(p)} onDelete={() => setDeleting(p)} /></td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {form !== undefined && <AssignmentDialog scope={scope} subnets={manageable} item={form} onClose={() => setForm(undefined)} />}
      <DeleteDialog what="address" open={deleting !== null} onClose={() => { setDeleting(null); remove.reset(); }} onConfirm={() => deleting && remove.mutate(deleting)} loading={remove.isPending} error={remove.error}>
        <p>Release {deleting?.address}? Only the record is removed.</p>
      </DeleteDialog>
    </Card>
  );
}

// --- Internet connections ----------------------------------------------------------------------------------------------

function ConnectionDialog({ item, onClose }: { item: InternetConnection; onClose: () => void }) {
  const toast = useToast();
  const [provider, setProvider] = useState(item.provider);
  const [circuit, setCircuit] = useState(item.circuitId);
  const [account, setAccount] = useState(item.accountNumber);
  const [down, setDown] = useState(item.bandwidthDownKbps === null ? "" : String(item.bandwidthDownKbps / 1000));
  const [up, setUp] = useState(item.bandwidthUpKbps === null ? "" : String(item.bandwidthUpKbps / 1000));
  const [statics, setStatics] = useState(item.staticAddresses.join(", "));
  const [end, setEnd] = useState(item.contractEnd ?? "");
  const mbit = (s: string): number | null => (s.trim() === "" || Number.isNaN(Number(s)) ? null : Math.round(Number(s) * 1000));
  const save = useApiMutation(
    () => api.put(`/assets/${item.assetId}/internet-connection`, {
      provider, circuitId: circuit, accountNumber: account, bandwidthDownKbps: mbit(down), bandwidthUpKbps: mbit(up), staticAddresses: lines(statics), contractEnd: orNull(end),
    }),
    { invalidate: REFRESH, onSuccess: () => { toast.success("Internet connection saved."); onClose(); } },
  );
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate();
  };
  const err = (f: string) => fieldError(save.error, f);
  return (
    <Dialog open onClose={onClose} size="lg" title={`Edit ${item.assetName}`} footer={<><Button onClick={onClose}>Cancel</Button><Button variant="primary" type="submit" form="connection-form" loading={save.isPending}>Save</Button></>}>
      <form id="connection-form" onSubmit={submit} className="grid grid-cols-1 gap-3 md:grid-cols-2">
        <TextField label="Provider" value={provider} onChange={(e) => setProvider(e.target.value)} error={err("provider")} />
        <TextField label="Circuit ID" value={circuit} onChange={(e) => setCircuit(e.target.value)} error={err("circuitId")} />
        <TextField label="Account number" value={account} onChange={(e) => setAccount(e.target.value)} error={err("accountNumber")} />
        <TextField label="Contract ends" type="date" value={end} onChange={(e) => setEnd(e.target.value)} error={err("contractEnd")} />
        <TextField label="Download (Mbit/s)" inputMode="decimal" value={down} onChange={(e) => setDown(e.target.value)} error={err("bandwidthDownKbps")} />
        <TextField label="Upload (Mbit/s)" inputMode="decimal" value={up} onChange={(e) => setUp(e.target.value)} error={err("bandwidthUpKbps")} />
        <TextField className="md:col-span-2" label="Static addresses" value={statics} onChange={(e) => setStatics(e.target.value)} hint="Separated by commas." error={err("staticAddresses")} />
        <div className="md:col-span-2"><InlineError error={save.error} fields={["provider", "circuitId", "accountNumber", "contractEnd", "bandwidthDownKbps", "bandwidthUpKbps", "staticAddresses"]} /></div>
      </form>
    </Dialog>
  );
}

function ConnectionsCard({ scope }: { scope: Scope }) {
  const list = useList<InternetConnection>(`/organizations/${scope.organizationId}/internet-connections`, q(scope));
  const [form, setForm] = useState<InternetConnection | null>(null);
  return (
    <Card title="Internet connections">
      {list.isPending ? <Spinner /> : list.isError ? <ErrorState error={list.error} onRetry={() => void list.refetch()} compact /> : list.items.length === 0 ? (
        <EmptyState compact title="No internet connections">Add an asset of the kind Internet connection on the Assets tab, then record its provider and circuit here.</EmptyState>
      ) : (
        <TableWrap>
          <table className="w-full text-sm" aria-label="Internet connections">
            <thead><tr><th className={th}>Connection</th>{scope.showSite && <th className={th}>Site</th>}<th className={th}>Provider</th><th className={th}>Circuit and account</th><th className={th}>Speed</th><th className={th}>Static addresses</th><th className={th}>Contract ends</th><th className={th}><span className="sr-only">Actions</span></th></tr></thead>
            <tbody className="divide-y divide-line">
              {list.items.map((c) => (
                <tr key={c.assetId}>
                  <td className={td}>{c.assetName}</td>{scope.showSite && <td className={td}>{c.siteName}</td>}
                  <td className={td}>{c.provider || "—"}</td>
                  <td className={td}>{c.circuitId || "—"}{c.accountNumber && <span className="block text-xs text-muted">Account {c.accountNumber}</span>}</td>
                  <td className={td}>{c.bandwidthDownKbps === null && c.bandwidthUpKbps === null ? "—" : `${kbps(c.bandwidthDownKbps)} down, ${kbps(c.bandwidthUpKbps)} up`}</td>
                  <td className={`${td} font-mono`}>{c.staticAddresses.join(", ") || "—"}</td>
                  <td className={td}>{c.contractEnd ? formatDate(c.contractEnd) : "—"}</td>
                  <td className={td}>{c.canManage && <span className="flex justify-end"><IconButton label={`Edit ${c.assetName}`} onClick={() => setForm(c)}><Pencil className="size-4" aria-hidden /></IconButton></span>}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {form && <ConnectionDialog item={form} onClose={() => setForm(null)} />}
    </Card>
  );
}

/** The network documentation of a site, or of every site of an organization. */
export function NetworkPanel({ organizationId, siteId }: { organizationId: string; siteId?: string }) {
  const sites = useList<Site>(`/organizations/${organizationId}/sites`);
  if (sites.isPending) return <Spinner />;
  if (sites.isError) return <ErrorState error={sites.error} onRetry={() => void sites.refetch()} />;
  const scope: Scope = {
    organizationId,
    siteId,
    manageSites: sites.items.filter((s) => s.canManageDocumentation && (!siteId || s.id === siteId)),
    showSite: !siteId && sites.items.length > 1,
  };
  return (
    <div className="flex flex-col gap-4">
      <VlansCard scope={scope} />
      <SubnetsCard scope={scope} />
      <AssignmentsCard scope={scope} />
      <ConnectionsCard scope={scope} />
    </div>
  );
}
