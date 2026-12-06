import type { LinuxFirewallInterface, LinuxFirewallRule, LinuxFirewallZone } from "../../api/types";
import { AddressChips } from "./AddressChips";
import { ChoiceField, type Choice } from "./ChoiceField";
import { SelectField, TextField } from "../ui";

/** What the computer offers for the form's drop-downs, read with its rules. */
export interface LinuxHost {
  zones?: LinuxFirewallZone[];
  services?: string[];
  interfaces?: LinuxFirewallInterface[];
  /** ufw's application profiles. */
  appProfiles?: string[];
  /** This computer's and the management networks, as chips for the address. */
  networks?: string[];
}

export const BLANK_LINUX: LinuxFirewallRule = { action: "allow", direction: "in", protocol: "tcp", port: "", address: "", zone: "", comment: "", family: "", interface: "", service: "", icmpType: "" };

const ICMP_TYPES: Choice[] = [
  { value: "echo-request", label: "Echo request (ping)" },
  { value: "echo-reply", label: "Echo reply" },
  { value: "destination-unreachable", label: "Destination unreachable" },
  { value: "time-exceeded", label: "Time exceeded" },
];

/** A library rule as the Linux form's rule: an inbound allow. A firewalld service or ufw profile stands for the entry when the backend has one. */
export function linuxRuleFromLibrary(rule: { protocol: string; port?: string; icmpType?: string }, entry: { firewalld?: string; ufw?: string }, backend: string): LinuxFirewallRule {
  const service = backend === "firewalld" ? entry.firewalld : backend === "ufw" ? entry.ufw : undefined;
  if (service) return { ...BLANK_LINUX, service, protocol: "any" };
  return { ...BLANK_LINUX, protocol: rule.protocol as LinuxFirewallRule["protocol"], port: rule.port ?? "", icmpType: rule.icmpType ?? "" };
}

/** Which fields a backend can carry (plan 3.3). */
export function linuxCaps(backend: string) {
  const firewalld = backend === "firewalld";
  const ufw = backend === "ufw";
  return {
    firewalld,
    direction: !firewalld,
    interface: backend === "nftables" || backend === "iptables" || ufw,
    family: true,
    icmpType: backend !== "ufw",
    limit: ufw,
    service: firewalld || ufw,
    zone: firewalld,
    comment: !firewalld,
  };
}

/** The rule sent for the form's values: only the fields the backend carries, with a service rule free of protocol and port. */
export function linuxRuleToSend(r: LinuxFirewallRule, backend: string): LinuxFirewallRule {
  const c = linuxCaps(backend);
  const icmp = r.protocol === "icmp" || r.protocol === "icmpv6";
  const out: LinuxFirewallRule = { action: r.action, direction: c.direction ? r.direction : "in", protocol: r.protocol };
  if (r.service && c.service) {
    return { ...out, protocol: "any", service: r.service, address: r.address || undefined, zone: c.zone ? r.zone || undefined : undefined, family: c.family ? r.family || undefined : undefined };
  }
  if (r.protocol === "tcp" || r.protocol === "udp") out.port = r.port;
  if (r.address) out.address = r.address;
  if (c.zone && r.zone) out.zone = r.zone;
  if (c.comment && r.comment) out.comment = r.comment;
  if (r.family && c.family) out.family = r.family;
  if (c.interface && r.interface) out.interface = r.interface;
  if (icmp && c.icmpType && r.icmpType) out.icmpType = r.icmpType;
  return out;
}

/**
 * The fields of one Linux firewall rule, for the device's Firewall tab and the organization template editor. Which
 * fields show depends on the backend; zones, interfaces and services are the computer's own (`host`).
 */
export function LinuxRuleForm({
  rule,
  onChange,
  backend,
  host = {},
  errors = {},
}: {
  rule: LinuxFirewallRule;
  onChange: (r: LinuxFirewallRule) => void;
  backend: string;
  host?: LinuxHost;
  /** Field errors by field name. */
  errors?: Record<string, string | null | undefined>;
}) {
  const c = linuxCaps(backend);
  const set = (patch: Partial<LinuxFirewallRule>) => onChange({ ...rule, ...patch });
  const icmp = rule.protocol === "icmp" || rule.protocol === "icmpv6";
  const services: Choice[] = [...(host.services ?? []), ...(host.appProfiles ?? [])].filter((x, i, a) => a.indexOf(x) === i).map((s) => ({ value: s, label: s }));
  const byService = !!rule.service;
  return (
    <div className="grid grid-cols-1 gap-3.5 sm:grid-cols-2">
      <SelectField label="Action" value={rule.action} onChange={(e) => set({ action: e.target.value as LinuxFirewallRule["action"] })} error={errors.action}>
        <option value="allow">Allow</option>
        <option value="deny">Deny (drop)</option>
        <option value="reject">Reject (tell the sender)</option>
        {c.limit && <option value="limit">Limit (slow repeated attempts)</option>}
      </SelectField>
      {c.direction && (
        <SelectField label="Direction" value={rule.direction} onChange={(e) => set({ direction: e.target.value as LinuxFirewallRule["direction"] })} error={errors.direction}>
          <option value="in">Inbound</option>
          <option value="out">Outbound</option>
        </SelectField>
      )}
      {c.service && services.length > 0 && (
        <ChoiceField
          label={backend === "ufw" ? "Application profile" : "Service"}
          value={rule.service ?? ""}
          onChange={(s) => set({ service: s })}
          choices={services}
          anyLabel="No, use a protocol and port"
          hint="A service stands for its protocol and ports."
          error={errors.service}
        />
      )}
      {!byService && (
        <SelectField label="Protocol" value={rule.protocol} onChange={(e) => set({ protocol: e.target.value as LinuxFirewallRule["protocol"] })} error={errors.protocol}>
          <option value="tcp">TCP</option>
          <option value="udp">UDP</option>
          <option value="icmp">ICMP (IPv4)</option>
          <option value="icmpv6">ICMPv6</option>
          <option value="any">Any (needs an address)</option>
        </SelectField>
      )}
      {!byService && (rule.protocol === "tcp" || rule.protocol === "udp") && (
        <TextField label="Port" value={rule.port ?? ""} onChange={(e) => set({ port: e.target.value })} error={errors.port} hint="A port, or a range such as 8000-8100." inputMode="numeric" />
      )}
      {!byService && icmp && c.icmpType && (
        <ChoiceField label="ICMP type" value={rule.icmpType ?? ""} onChange={(t) => set({ icmpType: t })} choices={ICMP_TYPES} anyLabel="Every type" other error={errors.icmpType} />
      )}
      <AddressChips
        id="lfw-address"
        label="Address"
        value={rule.address ?? ""}
        onChange={(a) => set({ address: a })}
        networks={host.networks}
        error={errors.address}
        hint={rule.direction === "out" && !c.firewalld ? "Where the traffic goes. Empty is anywhere." : "Where the traffic comes from. Empty is anywhere."}
        placeholder="10.0.0.0/8"
      />
      <SelectField label="IP version" value={rule.family ?? ""} onChange={(e) => set({ family: e.target.value as LinuxFirewallRule["family"] })} error={errors.family}>
        <option value="">IPv4 and IPv6</option>
        <option value="ipv4">IPv4 only</option>
        <option value="ipv6">IPv6 only</option>
      </SelectField>
      {c.interface && (host.interfaces?.length ?? 0) > 0 && (
        <ChoiceField
          label="Interface"
          value={rule.interface ?? ""}
          onChange={(i) => set({ interface: i })}
          anyLabel="Any interface"
          other
          choices={(host.interfaces ?? []).map((i) => ({ value: i.name, label: `${i.name}${i.addresses.length ? ` (${i.addresses.join(", ")})` : ""}` }))}
          error={errors.interface}
        />
      )}
      {c.zone &&
        ((host.zones?.length ?? 0) > 0 ? (
          <ChoiceField
            label="Zone"
            value={rule.zone ?? ""}
            onChange={(z) => set({ zone: z })}
            anyLabel="The default zone"
            other
            choices={(host.zones ?? []).map((z) => ({ value: z.name, label: `${z.name}${z.default ? " (default)" : ""}${z.active ? "" : ", not in use"}` }))}
            error={errors.zone}
          />
        ) : (
          <TextField label="Zone" value={rule.zone ?? ""} onChange={(e) => set({ zone: e.target.value })} error={errors.zone} hint="Empty is the default zone." />
        ))}
      {c.comment && <TextField label="Comment" value={rule.comment ?? ""} onChange={(e) => set({ comment: e.target.value })} error={errors.comment} className="sm:col-span-2" />}
    </div>
  );
}
