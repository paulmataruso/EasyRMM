import type { FirewallChoices } from "../../api/types";
import { Field, Input, Select, SelectField, TextField } from "../ui";
import { AddressChips, WINDOWS_ADDRESS_KEYWORDS } from "./AddressChips";
import { ChoiceField, type Choice } from "./ChoiceField";
import { ProgramPicker, type WinHost } from "./ProgramPicker";
import { WIN_PROFILES, type WinRuleValues } from "./windowsRule";

const PROTOCOLS: Choice[] = [
  { value: "TCP", label: "TCP" },
  { value: "UDP", label: "UDP" },
  { value: "ICMPv4", label: "ICMPv4" },
  { value: "ICMPv6", label: "ICMPv6" },
  { value: "47", label: "GRE (47)" },
  { value: "2", label: "IGMP (2)" },
];

const ICMP_TYPES: Choice[] = [
  { value: "8", label: "Echo request (ping)" },
  { value: "0", label: "Echo reply" },
  { value: "3", label: "Destination unreachable" },
  { value: "11", label: "Time exceeded" },
  { value: "128", label: "ICMPv6 echo request" },
  { value: "129", label: "ICMPv6 echo reply" },
];

const INTERFACE_TYPES: Choice[] = [
  { value: "Wired", label: "Wired" },
  { value: "Wireless", label: "Wireless" },
  { value: "RemoteAccess", label: "Remote access" },
];

const EDGE: Choice[] = [
  { value: "Allow", label: "Allow" },
  { value: "DeferToUser", label: "Defer to the user" },
  { value: "DeferToApp", label: "Defer to the application" },
];

const PORT_KEYWORDS: Choice[] = [
  { value: "RPC", label: "RPC dynamic ports (RPC)" },
  { value: "RPCEPMap", label: "RPC endpoint mapper (RPCEPMap)" },
  { value: "IPHTTPSIn", label: "IP-HTTPS in (IPHTTPSIn)" },
  { value: "Teredo", label: "Teredo" },
  { value: "PlayToDiscovery", label: "Play To discovery" },
];

const PORTS_HINT = "A port, a range or a list such as 80,443,8000-8100. Needs the TCP or UDP protocol.";

/**
 * The fields of one Windows firewall rule, shared by the device's Firewall tab, the organization template editor and (with
 * no `host`) the Group Policy editor. Drop-downs wherever the product or the computer knows the choices: the computer's
 * installed programs, services and adapters (`host`, `choices`), protocols, ICMP types, profiles, interface types.
 */
export function WindowsRuleForm({
  values,
  onChange,
  choices,
  host,
  networks = [],
  editing = false,
  idPrefix = "fwr",
}: {
  values: WinRuleValues;
  onChange: (v: WinRuleValues) => void;
  /** Services and adapters of the computer. */
  choices?: FirewallChoices | null;
  /** The installed programs and the file browser of the computer. */
  host?: WinHost;
  /** The computer's own and the management networks, offered as chips for the address fields. */
  networks?: string[];
  editing?: boolean;
  idPrefix?: string;
}) {
  const v = values;
  const set = <K extends keyof WinRuleValues>(k: K, val: WinRuleValues[K]) => onChange({ ...v, [k]: val });
  const id = (n: string) => `${idPrefix}-${n}`;
  const inbound = v.direction === "Inbound";
  const icmp = v.protocol === "ICMPv4" || v.protocol === "ICMPv6";
  const portsOk = v.protocol === "TCP" || v.protocol === "UDP" || v.protocol === "";
  return (
    <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
      <TextField label="Name" value={v.displayName} maxLength={256} onChange={(e) => set("displayName", e.target.value)} className="sm:col-span-2" />
      <SelectField label="Direction" value={v.direction} onChange={(e) => set("direction", e.target.value)}>
        <option value="Inbound">Inbound</option>
        <option value="Outbound">Outbound</option>
      </SelectField>
      <SelectField label="Action" value={v.action} onChange={(e) => set("action", e.target.value)}>
        <option value="Allow">Allow</option>
        <option value="Block">Block</option>
      </SelectField>
      <ChoiceField label="Protocol" value={v.protocol} onChange={(p) => set("protocol", p)} choices={PROTOCOLS} anyLabel="Any" other hint="A protocol number from 0 to 255." />
      {icmp && <ChoiceField label="ICMP type" value={v.icmpType} onChange={(t) => set("icmpType", t)} choices={ICMP_TYPES} anyLabel="Any type" other hint="A type number, or type:code." />}
      <fieldset>
        <legend className="mb-1 block text-xs font-medium text-muted">Profiles</legend>
        <div className="flex gap-3 text-sm">
          {WIN_PROFILES.map((p) => (
            <label key={p} className="inline-flex items-center gap-1">
              <input type="checkbox" checked={v.profiles.includes(p)} onChange={(e) => set("profiles", e.target.checked ? [...v.profiles, p] : v.profiles.filter((x) => x !== p))} /> {p}
            </label>
          ))}
        </div>
        <p className="mt-1 text-xs text-subtle">None ticked means every profile.</p>
      </fieldset>
      <div>
        <Field label="Local ports" htmlFor={id("lport")} hint={PORTS_HINT}>
          <Input id={id("lport")} value={v.localPort} onChange={(e) => set("localPort", e.target.value)} placeholder="Any" disabled={icmp} />
        </Field>
        {inbound && portsOk && (
          <Select aria-label="Local port keyword" className="mt-1.5" value="" onChange={(e) => e.target.value && onChange({ ...v, localPort: e.target.value, protocol: v.protocol || "TCP" })}>
            <option value="">Port keywords…</option>
            {PORT_KEYWORDS.map((k) => (
              <option key={k.value} value={k.value}>
                {k.label}
              </option>
            ))}
          </Select>
        )}
      </div>
      <Field label="Remote ports" htmlFor={id("rport")}>
        <Input id={id("rport")} value={v.remotePort} onChange={(e) => set("remotePort", e.target.value)} placeholder="Any" disabled={icmp} />
      </Field>
      <ProgramPicker id={id("program")} value={v.program} onChange={(p) => set("program", p)} host={host} />
      {choices ? (
        <ChoiceField
          label="Service"
          value={v.service}
          onChange={(s) => set("service", s)}
          anyLabel="Any service"
          other
          hint="Applies the rule to one Windows service."
          choices={(choices.services ?? []).map((s) => ({ value: s.name, label: `${s.displayName} (${s.name})` }))}
        />
      ) : (
        <TextField label="Service" value={v.service} onChange={(e) => set("service", e.target.value)} placeholder="Any" hint="The short name of a Windows service." />
      )}
      <AddressChips id={id("local")} label="Local addresses" value={v.localAddress} onChange={(a) => set("localAddress", a)} keywords={WINDOWS_ADDRESS_KEYWORDS} />
      <AddressChips
        id={id("remote")}
        label="Remote addresses"
        value={v.remoteAddress}
        onChange={(a) => set("remoteAddress", a)}
        keywords={WINDOWS_ADDRESS_KEYWORDS}
        networks={networks}
        hint="Addresses, subnets, ranges or the keywords below, separated by commas."
      />
      <ChoiceField
        label="Interface type"
        value={v.interfaceType}
        onChange={(t) => set("interfaceType", t)}
        anyLabel="Any"
        choices={INTERFACE_TYPES}
        hint="Wired, Wireless and RemoteAccess, separated by commas."
        other
      />
      {choices ? (
        <ChoiceField
          label="Network adapter"
          value={v.interfaceAlias}
          onChange={(a) => set("interfaceAlias", a)}
          anyLabel="Any adapter"
          other
          choices={(choices.adapters ?? []).map((a) => ({ value: a.name, label: a.status ? `${a.name} (${a.status})` : a.name }))}
        />
      ) : (
        <TextField label="Network adapter" value={v.interfaceAlias} onChange={(e) => set("interfaceAlias", e.target.value)} placeholder="Any" />
      )}
      {inbound && <ChoiceField label="Edge traversal" value={v.edgeTraversalPolicy} onChange={(t) => set("edgeTraversalPolicy", t)} anyLabel="Block" choices={EDGE} />}
      <TextField
        label={editing ? "New description (leave empty to keep it)" : "Description"}
        id={id("desc")}
        value={v.description}
        maxLength={512}
        onChange={(e) => set("description", e.target.value)}
        className="sm:col-span-2"
      />
      <label className="inline-flex items-center gap-2 text-sm sm:col-span-2">
        <input type="checkbox" checked={v.enabled} onChange={(e) => set("enabled", e.target.checked)} /> Rule is enabled
      </label>
    </div>
  );
}
