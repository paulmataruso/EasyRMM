import type { FirewallRule } from "../../api/types";

export const WIN_PROFILES = ["Domain", "Private", "Public"] as const;

/** A rule as the Windows form holds it. An empty text field is "Any" (or "none"), which the computer shows as Any. */
export interface WinRuleValues {
  displayName: string;
  direction: string;
  action: string;
  enabled: boolean;
  protocol: string;
  localPort: string;
  remotePort: string;
  program: string;
  service: string;
  localAddress: string;
  remoteAddress: string;
  interfaceType: string;
  interfaceAlias: string;
  icmpType: string;
  edgeTraversalPolicy: string;
  description: string;
  profiles: string[];
}

export const BLANK_WIN: WinRuleValues = {
  displayName: "",
  direction: "Inbound",
  action: "Allow",
  enabled: true,
  protocol: "",
  localPort: "",
  remotePort: "",
  program: "",
  service: "",
  localAddress: "",
  remoteAddress: "",
  interfaceType: "",
  interfaceAlias: "",
  icmpType: "",
  edgeTraversalPolicy: "",
  description: "",
  profiles: [],
};

const unAny = (v: string | undefined) => (v && v !== "Any" ? v : "");

/** The form's values for a rule that is there. The description is not in the list, so it starts empty. */
export function winValuesFrom(rule: FirewallRule): WinRuleValues {
  return {
    displayName: rule.displayName,
    direction: rule.direction,
    action: rule.action,
    enabled: rule.enabled,
    protocol: unAny(rule.protocol),
    localPort: unAny(rule.localPort),
    remotePort: unAny(rule.remotePort),
    program: unAny(rule.program),
    service: unAny(rule.service),
    localAddress: unAny(rule.localAddress),
    remoteAddress: unAny(rule.remoteAddress),
    interfaceType: unAny(rule.interfaceType),
    interfaceAlias: unAny(rule.interfaceAlias),
    icmpType: unAny(rule.icmpType),
    edgeTraversalPolicy: rule.edgeTraversalPolicy && rule.edgeTraversalPolicy !== "Block" ? rule.edgeTraversalPolicy : "",
    description: rule.description ?? "",
    profiles: rule.profile && rule.profile !== "Any" ? rule.profile.split(",").filter(Boolean) : [],
  };
}

/** A copy for "Duplicate": same settings, a new name. */
export function duplicateOf(rule: FirewallRule): WinRuleValues {
  return { ...winValuesFrom(rule), displayName: `${rule.displayName} (copy)` };
}

const profileText = (p: string[]) => (p.length === 0 || p.length === 3 ? "" : WIN_PROFILES.filter((x) => p.includes(x)).join(","));

const TEXT_FIELDS = ["protocol", "localPort", "remotePort", "program", "service", "localAddress", "remoteAddress", "interfaceType", "interfaceAlias", "icmpType", "edgeTraversalPolicy"] as const;

/**
 * The parameters of a create, or of an update of `rule`: an update names the rule by its Name on the computer
 * (`ruleId`, so two rules that share a display name are told apart) and sends only what changed.
 */
export function winParams(v: WinRuleValues, rule?: FirewallRule): Record<string, unknown> {
  const params: Record<string, unknown> = {};
  const profile = profileText(v.profiles);
  if (!rule) {
    params.displayName = v.displayName.trim();
    params.direction = v.direction;
    params.action = v.action;
    if (!v.enabled) params.enabled = false;
    for (const k of TEXT_FIELDS) if (v[k].trim()) params[k] = v[k].trim();
    if (v.description.trim()) params.description = v.description.trim();
    if (profile) params.profile = profile;
    return params;
  }
  const was = winValuesFrom(rule);
  params.ruleId = rule.name;
  params.displayName = rule.displayName;
  if (v.displayName.trim() !== rule.displayName) params.newDisplayName = v.displayName.trim();
  if (v.direction !== rule.direction) params.direction = v.direction;
  if (v.action !== rule.action) params.action = v.action;
  if (v.enabled !== rule.enabled) params.enabled = v.enabled;
  for (const k of TEXT_FIELDS) {
    if (v[k].trim() !== was[k]) params[k] = v[k].trim() || (k === "edgeTraversalPolicy" ? "Block" : "Any");
  }
  if ((profile || "Any") !== (rule.profile || "Any")) params.profile = profile || "Any";
  if (v.description.trim() !== (rule.description ?? "").trim()) params.description = v.description.trim();
  return params;
}

/** A library rule as the Windows form's values (inbound allow of a port, or of an ICMP type). */
export function winValuesFromLibrary(label: string, rule: { protocol: string; port?: string; icmpType?: string }): WinRuleValues {
  const protocol = { tcp: "TCP", udp: "UDP", icmp: "ICMPv4", icmpv6: "ICMPv6" }[rule.protocol] ?? rule.protocol;
  const name = `${label} (${protocol}${rule.port ? ` ${rule.port}` : ""})`;
  return { ...BLANK_WIN, displayName: name, protocol, localPort: rule.port ?? "", icmpType: rule.icmpType ?? "" };
}

/** What is wrong with the values, in words; empty when they can be sent. */
export function winProblems(v: WinRuleValues): string[] {
  const out: string[] = [];
  const ports = v.localPort || v.remotePort;
  const keyword = /^(RPC|RPCEPMap|IPHTTPSIn|IPHTTPSOut|Teredo|PlayToDiscovery)$/.test(v.localPort) || /^(IPHTTPSOut)$/.test(v.remotePort);
  if (ports && v.protocol !== "TCP" && v.protocol !== "UDP" && !keyword) out.push("Ports need the TCP or UDP protocol.");
  if (v.icmpType && v.protocol !== "ICMPv4" && v.protocol !== "ICMPv6") out.push("An ICMP type needs the ICMPv4 or ICMPv6 protocol.");
  if (v.edgeTraversalPolicy && v.direction === "Outbound") out.push("Edge traversal is for inbound rules.");
  return out;
}
