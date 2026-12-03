import { useState, type FormEvent } from "react";
import type { DnsRecord, DnsStatus, DnsZone, DnsZoneDetail } from "../../../../../api/types";
import { ConfirmDialog, Dialog } from "../../../../../components/Dialog";
import { Alert, Button, InlineError, SelectField, TextField } from "../../../../../components/ui";
import { confirmText, useWinmodChange } from "../../winmod";
import { DATA_HINT, isProtectedRecord, RECORD_TYPES, relName } from "./dnsText";

type Change = ReturnType<typeof useWinmodChange>;

/** Adds a record, or (with `record`) changes its data and TTL; the name and type are what identify it. */
export function RecordDialog({
  zone,
  record,
  change,
  onClose,
}: {
  zone: string;
  record: DnsRecord | null;
  change: Change;
  onClose: () => void;
}) {
  const editing = record !== null;
  const [name, setName] = useState(record?.name ?? "");
  const [type, setType] = useState(record?.type ?? "A");
  const [data, setData] = useState(record?.data ?? "");
  const [ttl, setTtl] = useState(record ? String(record.ttl) : "3600");
  const rel = relName(zone, name.trim());
  const protectedName = rel !== "" && isProtectedRecord(zone, rel);
  const ttlNum = Number(ttl);
  const ttlOk = Number.isInteger(ttlNum) && ttlNum >= 1 && ttlNum <= 604800;

  function submit(e: FormEvent) {
    e.preventDefault();
    const base = { zone, name: name.trim(), type };
    change.mutate(
      editing
        ? { action: "dns.record_set", params: { ...base, data: record.data, newData: data.trim(), newTtl: ttlNum } }
        : { action: "dns.record_add", params: { ...base, data: data.trim(), ttl: ttlNum } },
      { onSuccess: onClose },
    );
  }

  return (
    <Dialog
      open
      onClose={onClose}
      title={editing ? "Change DNS record" : "Add DNS record"}
      description={`Zone ${zone}`}
    >
      <form onSubmit={submit} className="flex flex-col gap-3">
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} disabled={editing} hint="Relative to the zone; @ is the zone itself." required />
        <SelectField label="Type" value={type} onChange={(e) => setType(e.target.value)} disabled={editing}>
          {RECORD_TYPES.map((t) => (
            <option key={t}>{t}</option>
          ))}
        </SelectField>
        <TextField label="Data" value={data} onChange={(e) => setData(e.target.value)} hint={DATA_HINT[type]} required />
        <TextField label="TTL (seconds)" value={ttl} onChange={(e) => setTtl(e.target.value)} inputMode="numeric" error={ttlOk ? undefined : "Use 1 to 604800."} />
        {protectedName && (
          <Alert tone="warn">This name helps computers find domain controllers. Active Directory maintains it, and the server refuses to change it.</Alert>
        )}
        <InlineError error={change.error} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
          <Button type="submit" variant="primary" loading={change.isPending} disabled={!name.trim() || !data.trim() || !ttlOk || protectedName}>
            {editing ? "Save" : "Add record"}
          </Button>
        </div>
      </form>
    </Dialog>
  );
}

export function RemoveRecordDialog({ zone, record, change, onClose }: { zone: string; record: DnsRecord; change: Change; onClose: () => void }) {
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Remove DNS record"
      confirmLabel="Remove record"
      tone="danger"
      loading={change.isPending}
      error={change.error}
      onConfirm={() =>
        change.mutate(
          { action: "dns.record_remove", params: { zone, name: record.name, type: record.type, data: record.data } },
          { onSuccess: onClose },
        )
      }
    >
      Remove the {record.type} record <strong>{record.name}</strong> ({record.data}) from {zone}? Computers that cached it keep the answer until its TTL ends.
    </ConfirmDialog>
  );
}

/** Tier 3: every record of a name, confirmed by typing the name; the console asks for the second factor. */
export function RemoveAllDialog({ zone, name, change, onClose }: { zone: string; name: string; change: Change; onClose: () => void }) {
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Remove every record of this name"
      confirmLabel="Remove all"
      tone="danger"
      confirmText={name}
      loading={change.isPending}
      error={change.error}
      onConfirm={() =>
        change.mutate(
          { action: "dns.record_remove_all", params: { zone, name }, confirm: confirmText("dns.record_remove_all", name) },
          { onSuccess: onClose },
        )
      }
    >
      This removes every record named <strong>{name}</strong> in {zone}, of every type. It needs a second factor.
    </ConfirmDialog>
  );
}

const STORAGE = [
  ["file", "File (this server only)"],
  ["ad_domain", "Active Directory, all domain controllers in the domain"],
  ["ad_forest", "Active Directory, all domain controllers in the forest"],
  ["ad_legacy", "Active Directory, all domain controllers (legacy scope)"],
] as const;

export function CreateZoneDialog({ change, onClose }: { change: Change; onClose: () => void }) {
  const [zone, setZone] = useState("");
  const [storageKind, setStorage] = useState<string>("file");
  const [update, setUpdate] = useState("None");
  const secureOk = storageKind !== "file";
  return (
    <Dialog open onClose={onClose} title="Create DNS zone" description="A primary zone. Reverse zones end in .in-addr.arpa.">
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          change.mutate(
            { action: "dns.zone_create", params: { zone: zone.trim(), storage: storageKind, dynamicUpdate: secureOk ? update : "None" } },
            { onSuccess: onClose },
          );
        }}
      >
        <TextField label="Zone name" value={zone} onChange={(e) => setZone(e.target.value)} required />
        <SelectField label="Stored in" value={storageKind} onChange={(e) => setStorage(e.target.value)}>
          {STORAGE.map(([v, l]) => (
            <option key={v} value={v}>{l}</option>
          ))}
        </SelectField>
        <SelectField label="Dynamic updates" value={secureOk ? update : "None"} onChange={(e) => setUpdate(e.target.value)} disabled={!secureOk} hint={secureOk ? undefined : "Secure updates need an Active Directory zone."}>
          <option value="None">None</option>
          <option value="Secure">Secure only</option>
        </SelectField>
        <InlineError error={change.error} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
          <Button type="submit" variant="primary" loading={change.isPending} disabled={!zone.trim()}>Create zone</Button>
        </div>
      </form>
    </Dialog>
  );
}

export function RemoveZoneDialog({ zone, change, onClose }: { zone: DnsZone; change: Change; onClose: () => void }) {
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Remove DNS zone"
      confirmLabel="Remove zone"
      tone="danger"
      confirmText={zone.name}
      loading={change.isPending}
      error={change.error}
      onConfirm={() =>
        change.mutate({ action: "dns.zone_remove", params: { zone: zone.name }, confirm: confirmText("dns.zone_remove", zone.name) }, { onSuccess: onClose })
      }
    >
      This deletes the zone <strong>{zone.name}</strong> and every record in it.
      {zone.adIntegrated && " It is stored in Active Directory, so the other domain controllers in its scope receive the deletion and it cannot be undone from this server."}{" "}
      It needs a second factor.
    </ConfirmDialog>
  );
}

/** Dynamic updates: none or secure here; allowing unauthenticated updates is its own, confirmed, action. */
export function UpdateDialog({ zone, change, onClose }: { zone: DnsZone; change: Change; onClose: () => void }) {
  const [mode, setMode] = useState(zone.dynamicUpdate === "Secure" ? "Secure" : zone.dynamicUpdate === "None" ? "None" : "NonsecureAndSecure");
  const [typed, setTyped] = useState("");
  const open = mode === "NonsecureAndSecure";
  const unchanged = mode === zone.dynamicUpdate;
  const blocked = unchanged || (open && typed.trim() !== zone.name) || (zone.adIntegrated && mode === "None") || (!zone.adIntegrated && mode === "Secure");
  return (
    <Dialog open onClose={onClose} title="Dynamic updates" description={zone.name}>
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          change.mutate(
            open
              ? { action: "dns.zone_allow_nonsecure", params: { zone: zone.name }, confirm: confirmText("dns.zone_allow_nonsecure", zone.name) }
              : { action: "dns.zone_set_update", params: { zone: zone.name, mode } },
            { onSuccess: onClose },
          );
        }}
      >
        <SelectField label="Who may register names" value={mode} onChange={(e) => setMode(e.target.value)}>
          <option value="None" disabled={zone.adIntegrated}>No one (records are added by hand)</option>
          <option value="Secure" disabled={!zone.adIntegrated}>Domain members only (secure)</option>
          <option value="NonsecureAndSecure">Anyone, without authentication</option>
        </SelectField>
        {zone.adIntegrated && <p className="text-xs text-muted">Turning updates off in an Active Directory zone would stop domain computers registering their names, so it is not offered.</p>}
        {open && (
          <Alert tone="warn" title="Unauthenticated updates">
            Any computer that can reach this server could add or replace records in this zone. Type <strong>{zone.name}</strong> to allow it. It needs a second factor.
            <TextField label="Zone name" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
          </Alert>
        )}
        <InlineError error={change.error} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
          <Button type="submit" variant={open ? "danger" : "primary"} loading={change.isPending} disabled={blocked}>Save</Button>
        </div>
      </form>
    </Dialog>
  );
}

/** Sets the forwarders: a list of addresses, or none (the server then asks the root servers). */
export function ForwardersDialog({ status, change, onClose }: { status: DnsStatus; change: Change; onClose: () => void }) {
  const [list, setList] = useState(status.forwarders.join(", "));
  const [root, setRoot] = useState(status.useRootHint ?? true);
  const items = list.split(",").map((x) => x.trim()).filter(Boolean);
  const tooMany = items.length > 10;
  return (
    <Dialog open onClose={onClose} title="DNS forwarders" description="Where this server sends names it cannot answer">
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          change.mutate(
            { action: "dns.forwarders_set", params: items.length ? { forwarders: items.join(","), useRootHint: root } : {} },
            { onSuccess: onClose },
          );
        }}
      >
        <TextField label="Forwarder addresses" value={list} onChange={(e) => setList(e.target.value)} hint="IP addresses, separated by commas. Leave empty for none; at most 10." error={tooMany ? "Use at most 10 addresses." : undefined} />
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={root} disabled={items.length === 0} onChange={(e) => setRoot(e.target.checked)} />
          Ask the root servers when no forwarder answers
        </label>
        <InlineError error={change.error} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
          <Button type="submit" variant="primary" loading={change.isPending} disabled={tooMany}>Save</Button>
        </div>
      </form>
    </Dialog>
  );
}

/** Scavenging deletes records that were not refreshed; it is off until someone turns it on. */
export function ScavengingDialog({ status, change, onClose }: { status: DnsStatus; change: Change; onClose: () => void }) {
  const [on, setOn] = useState(status.scavengingOn ?? false);
  const [every, setEvery] = useState(String(status.scavengingHours || 168));
  const [refresh, setRefresh] = useState(String(status.refreshHours ?? 168));
  const [norefresh, setNorefresh] = useState(String(status.noRefreshHours ?? 168));
  const valid = (v: string) => Number.isInteger(Number(v)) && Number(v) >= 1 && Number(v) <= 8760;
  const ok = !on || (valid(every) && valid(refresh) && valid(norefresh));
  return (
    <Dialog open onClose={onClose} title="DNS scavenging" description="Removing records that computers stopped refreshing">
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          change.mutate(
            { action: "dns.scavenging_set", params: on ? { enabled: true, intervalHours: Number(every), refreshHours: Number(refresh), noRefreshHours: Number(norefresh) } : { enabled: false } },
            { onSuccess: onClose },
          );
        }}
      >
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={on} onChange={(e) => setOn(e.target.checked)} />
          Remove old records on a schedule
        </label>
        {on && (
          <>
            <TextField label="Scavenge every (hours)" value={every} onChange={(e) => setEvery(e.target.value)} inputMode="numeric" error={valid(every) ? undefined : "Use 1 to 8760."} />
            <TextField label="No-refresh period (hours)" value={norefresh} onChange={(e) => setNorefresh(e.target.value)} inputMode="numeric" error={valid(norefresh) ? undefined : "Use 1 to 8760."} />
            <TextField label="Refresh period (hours)" value={refresh} onChange={(e) => setRefresh(e.target.value)} inputMode="numeric" error={valid(refresh) ? undefined : "Use 1 to 8760."} />
            <Alert tone="warn">A record that is not refreshed within both periods is deleted. Static records, which have no time stamp, are kept. This sets the server's default; each zone must also have aging on.</Alert>
          </>
        )}
        <InlineError error={change.error} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
          <Button type="submit" variant="primary" loading={change.isPending} disabled={!ok}>Save</Button>
        </div>
      </form>
    </Dialog>
  );
}

const TRANSFER_FROM: Record<string, string> = { NoTransfer: "none", TransferToZoneNameServer: "name_servers", TransferToSecureServers: "listed" };
const NOTIFY_FROM: Record<string, string> = { NoNotify: "none", Notify: "name_servers", NotifyServers: "listed" };

/** Who may copy a primary zone, and who is told when it changes. Copying to any server is not offered. */
export function TransferDialog({ zone, change, onClose }: { zone: DnsZoneDetail; change: Change; onClose: () => void }) {
  const [transfer, setTransfer] = useState(TRANSFER_FROM[zone.transfer] ?? "none");
  const [notify, setNotify] = useState(NOTIFY_FROM[zone.notify] ?? "none");
  const [servers, setServers] = useState((transfer === "listed" ? zone.secondaryServers : zone.notifyServers).join(", "));
  const needs = transfer === "listed" || notify === "listed";
  const items = servers.split(",").map((x) => x.trim()).filter(Boolean);
  return (
    <Dialog open onClose={onClose} title="Zone transfers" description={zone.name}>
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          change.mutate(
            { action: "dns.zone_set_transfer", params: { zone: zone.name, transfer, notify, ...(needs ? { servers: items.join(",") } : {}) } },
            { onSuccess: onClose },
          );
        }}
      >
        {zone.transfer === "TransferAnyServer" && <Alert tone="warn">This zone can be copied by any server today. Saving here closes that.</Alert>}
        <SelectField label="Who may copy the zone" value={transfer} onChange={(e) => setTransfer(e.target.value)}>
          <option value="none">No one</option>
          <option value="name_servers">The zone's name servers (NS records)</option>
          <option value="listed">Only the servers I list</option>
        </SelectField>
        <SelectField label="Who is told of a change" value={notify} onChange={(e) => setNotify(e.target.value)}>
          <option value="none">No one</option>
          <option value="name_servers">The zone's name servers</option>
          <option value="listed">Only the servers I list</option>
        </SelectField>
        {needs && <TextField label="Server addresses" value={servers} onChange={(e) => setServers(e.target.value)} hint="IP addresses, separated by commas." required />}
        <InlineError error={change.error} />
        <div className="flex justify-end gap-2 pt-1">
          <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
          <Button type="submit" variant="primary" loading={change.isPending} disabled={needs && items.length === 0}>Save</Button>
        </div>
      </form>
    </Dialog>
  );
}

/** Where an Active Directory zone is stored: this domain's controllers, the forest's, or all (legacy). Tier 3, confirmed by the zone name. */
export function ScopeDialog({ zone, change, onClose }: { zone: DnsZone; change: Change; onClose: () => void }) {
  const [scope, setScope] = useState((zone.replicationScope || "domain").toLowerCase());
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Replication scope"
      confirmLabel="Change scope"
      tone="danger"
      confirmText={zone.name}
      loading={change.isPending}
      error={change.error}
      onConfirm={() => change.mutate({ action: "dns.zone_set_scope", params: { zone: zone.name, scope }, confirm: confirmText("dns.zone_set_scope", zone.name) }, { onSuccess: onClose })}
    >
      <p className="mb-3 text-sm">Choose which domain controllers hold <strong>{zone.name}</strong>. A wider scope copies the zone to more servers; a narrower one removes it from the others. It needs a second factor.</p>
      <SelectField label="Replicate to" value={scope} onChange={(e) => setScope(e.target.value)}>
        <option value="domain">All DNS servers in this domain</option>
        <option value="forest">All DNS servers in the forest</option>
        <option value="legacy">All domain controllers in this domain (legacy)</option>
      </SelectField>
    </ConfirmDialog>
  );
}

export function ReloadDialog({ zone, change, onClose }: { zone: DnsZone; change: Change; onClose: () => void }) {
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Reload zone"
      confirmLabel="Reload"
      loading={change.isPending}
      error={change.error}
      onConfirm={() => change.mutate({ action: "dns.zone_reload", params: { zone: zone.name } }, { onSuccess: onClose })}
    >
      Reload <strong>{zone.name}</strong> from where it is stored? The server reads it again; answers may pause for a moment.
    </ConfirmDialog>
  );
}

export function CacheDialog({ change, onClose }: { change: Change; onClose: () => void }) {
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Clear the DNS cache"
      confirmLabel="Clear cache"
      loading={change.isPending}
      error={change.error}
      onConfirm={() => change.mutate({ action: "dns.cache_clear", params: {} }, { onSuccess: onClose })}
    >
      Remove every cached answer from this server? It asks other servers again, so the next lookups are slower.
    </ConfirmDialog>
  );
}

/** Tier 3: deletes stale records now. Confirmed by the computer's name. */
export function ScavengeNowDialog({ deviceName, change, onClose }: { deviceName: string; change: Change; onClose: () => void }) {
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Delete stale DNS records now"
      confirmLabel="Delete stale records"
      tone="danger"
      confirmText={deviceName}
      loading={change.isPending}
      error={change.error}
      onConfirm={() => change.mutate({ action: "dns.scavenging_run", params: { device: deviceName }, confirm: confirmText("dns.scavenging_run", deviceName) }, { onSuccess: onClose })}
    >
      Records that are old enough by their zone's aging settings are deleted now, not at the next scheduled run. They cannot be brought back from here. It needs a second factor.
    </ConfirmDialog>
  );
}

/** Tier 3: DNS stops answering while the service restarts. Confirmed by the computer's name. */
export function RestartDialog({ deviceName, change, onClose }: { deviceName: string; change: Change; onClose: () => void }) {
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Restart the DNS Server service"
      confirmLabel="Restart service"
      tone="danger"
      confirmText={deviceName}
      loading={change.isPending}
      error={change.error}
      onConfirm={() => change.mutate({ action: "dns.service_restart", params: { device: deviceName }, confirm: confirmText("dns.service_restart", deviceName) }, { onSuccess: onClose })}
    >
      Name lookups on this computer fail while the service restarts. It needs a second factor.
    </ConfirmDialog>
  );
}
