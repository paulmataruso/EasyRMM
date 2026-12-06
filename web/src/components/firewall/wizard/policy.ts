// The wizard's rules, apart from its screens: what a form holds, the specification it becomes, what stops it, and the
// words for every refusal.
import type { FwLibraryEntry, FwPlatform } from "../../../api/fwLibrary";
import type { PolicyExtraPort, PolicyFrom, PolicyIcmp, PolicyListening, PolicyPorts, PolicyPreview, PolicySpec } from "../../../api/fwPolicy";
import { portUnknown } from "../LibraryPicker";

export const PROFILES = ["Domain", "Private", "Public"];

export interface ServicePick {
  on: boolean;
  from: PolicyFrom;
  addresses: string;
}

export interface ExtraPortRow {
  protocol: "tcp" | "udp";
  port: string;
  from: PolicyFrom;
  addresses: string;
}

/** Everything the person answers. */
export interface WizardForm {
  profiles: string[];
  icmpEcho: PolicyIcmp;
  revertMinutes: number;
  services: Record<string, ServicePick>;
  extraPorts: ExtraPortRow[];
  /** Typed, comma separated. */
  management: string;
  virtualNetworks: boolean;
  /** Existing allow rules turned off, by id. */
  disabled: string[];
  /** Ids of the rules and of the "virtual-networks" the person has acknowledged. */
  acknowledged: string[];
}

export const BLANK_FORM: WizardForm = {
  profiles: [...PROFILES],
  icmpEcho: "any",
  revertMinutes: 10,
  services: {},
  extraPorts: [],
  management: "",
  virtualNetworks: true,
  disabled: [],
  acknowledged: [],
};

/** The service the computer is reached by: SSH on Linux, Remote Desktop on Windows. Always shown, always ticked first. */
export function accessService(platform: FwPlatform): string {
  return platform === "linux" ? "ssh" : "rdp";
}

export const splitList = (v: string): string[] =>
  v
    .split(/[,\s]+/)
    .map((x) => x.trim())
    .filter(Boolean);

/** The entries the wizard offers: inbound allows of the platform (composites such as the DC set included). */
export function offered(entries: FwLibraryEntry[], platform: FwPlatform): FwLibraryEntry[] {
  return entries.filter((e) => e.platforms.includes(platform) && (e.rules.length > 0 || (e.includes?.length ?? 0) > 0));
}

/** True when the entry's listening ports match a port the computer listens on now. */
export function listensNow(entry: FwLibraryEntry, listening: PolicyPreview["listening"]): boolean {
  if (!listening?.length) return false;
  return entry.rules.some((r) => r.port && listening.some((l) => l.protocol === r.protocol && l.port === r.port));
}

/** Start values: the access service ticked, and what the computer listens on (from an earlier preview) ticked too. */
export function initialServices(entries: FwLibraryEntry[], platform: FwPlatform, ports: PolicyPorts | undefined, listening: PolicyPreview["listening"]): Record<string, ServicePick> {
  const out: Record<string, ServicePick> = {};
  for (const e of offered(entries, platform)) {
    const unknown = portUnknown(e, ports);
    const on = !unknown && (e.id === accessService(platform) || (e.resolve === undefined && listensNow(e, listening)));
    out[e.id] = { on, from: e.id === accessService(platform) ? "any" : e.scope === "management" ? "management" : e.scope === "local" ? "local" : "any", addresses: "" };
  }
  return out;
}

/** What stops the person going on, before anything is sent. */
export function formProblems(form: WizardForm, platform: FwPlatform, ports: PolicyPorts | undefined, entries: FwLibraryEntry[]): string[] {
  const out: string[] = [];
  const picked = Object.entries(form.services).filter(([, p]) => p.on);
  const mgmt = splitList(form.management);
  const access = entries.find((e) => e.id === accessService(platform));
  if (access && portUnknown(access, ports)) {
    out.push(`This computer has not reported its ${platform === "linux" ? "SSH" : "Remote Desktop"} port yet. Read its firewall first, then start the wizard again.`);
  }
  if (platform === "windows" && form.profiles.length === 0) out.push("Choose at least one network profile.");
  for (const [id, p] of picked) {
    if (p.from === "management" && mgmt.length === 0) out.push(`${id} is allowed from the management networks, but none are given. Add one in the Networks step.`);
    if (p.from === "custom" && splitList(p.addresses).length === 0) out.push(`${id} is allowed from typed addresses, but none are typed.`);
  }
  if (form.icmpEcho === "management" && mgmt.length === 0) out.push("Ping from the management networks needs at least one network.");
  for (const x of form.extraPorts) {
    if (!x.port.trim()) out.push("An extra port is empty.");
    if (x.from === "management" && mgmt.length === 0) out.push(`Port ${x.port} is allowed from the management networks, but none are given.`);
    if (x.from === "custom" && splitList(x.addresses).length === 0) out.push(`Port ${x.port} is allowed from typed addresses, but none are typed.`);
  }
  if (!Number.isInteger(form.revertMinutes) || form.revertMinutes < 5 || form.revertMinutes > 30) out.push("The window is 5 to 30 minutes.");
  return out;
}

/** The specification the server is sent. */
export function buildSpec(form: WizardForm, opId: string, platform: FwPlatform): PolicySpec {
  const extra: PolicyExtraPort[] = form.extraPorts.map((x) => ({
    protocol: x.protocol,
    port: x.port.trim(),
    from: x.from,
    ...(x.from === "custom" ? { addresses: splitList(x.addresses) } : {}),
  }));
  return {
    opId,
    revertMinutes: form.revertMinutes,
    profiles: platform === "windows" ? form.profiles : [],
    icmpEcho: form.icmpEcho,
    services: Object.entries(form.services)
      .filter(([, p]) => p.on)
      .map(([id, p]) => ({ id, from: p.from, addresses: p.from === "custom" ? splitList(p.addresses) : [] })),
    extraPorts: extra,
    management: splitList(form.management),
    virtualNetworks: form.virtualNetworks,
    keep: form.disabled.map((ref) => ({ ref, disable: true })),
    acknowledged: form.acknowledged,
  };
}

/** The acknowledgement the server wants when virtual networks are turned off. */
export const VIRTUAL_ACK = "virtual-networks";

/** What will stop being reachable, as a line: Windows sends a sentence, Linux sends the listening socket. */
export function blockText(w: string | PolicyListening): string {
  if (typeof w === "string") return w;
  return `${w.protocol.toUpperCase()} ${w.port}${w.process ? ` (${w.process})` : ""} from other computers`;
}

/** The names of the bridges a preview found. */
export function bridgeNames(p: PolicyPreview | null | undefined): string[] {
  return (p?.bridges ?? []).map((b) => (typeof b === "string" ? b : (b.name ?? JSON.stringify(b))));
}

/** Words for every refusal the server or the computer can give. Unknown codes show the server's own message. */
const REFUSALS: Record<string, { title: string; text: string }> = {
  ports_unknown: { title: "The computer has not reported its ports", text: "EasyRMM will not guess the SSH or Remote Desktop port, because a wrong guess can lock you out. Read the computer's firewall, wait for it to report, then start again." },
  would_cut_session: { title: "An open session would be cut", text: "Someone is connected to this computer from an address the policy would block. Allow that address under Networks, or have the session end first." },
  unacknowledged_rules: { title: "Some existing rules could not be read", text: "Each rule EasyRMM could not understand must be acknowledged on the Existing rules step before the policy can be applied." },
  no_way_in: { title: "Nothing would let you in", text: "The policy allows no way to reach this computer (SSH on Linux, Remote Desktop or WinRM on Windows) from anywhere or from a management network. Allow it, or add a management network." },
  managed_elsewhere: { title: "Another tool manages this firewall", text: "Another program owns this computer's firewall, so EasyRMM does not change its policy." },
  container: { title: "This computer is a container", text: "A container does not own its firewall. Set the policy on its host." },
  no_firewall_tool: { title: "No firewall tool found", text: "This computer has no firewall that EasyRMM can manage." },
  revert_unavailable: { title: "The computer cannot put the change back by itself", text: "A change is only made when the computer can undo it on its own. This one cannot right now, so nothing was changed." },
  revert_pending: { title: "Another change is waiting", text: "This computer has a change that is not kept or put back yet. Keep or revert it first." },
  preview_required: { title: "Preview first", text: "The preview is missing or out of date. Go back one step and preview again." },
  spec_changed: { title: "Something changed since the preview", text: "The policy or the computer's ports changed after the preview. Preview again before applying." },
  inbound_rules_blocked_by_policy: { title: "Group Policy blocks inbound rules", text: "Group Policy turns off inbound allow rules on this computer, so the services could not be allowed. Change the Group Policy first." },
  local_rules_ignored: { title: "Group Policy ignores local rules", text: "Group Policy tells this computer to ignore firewall rules made on it. Change the Group Policy first." },
  managed_by_policy: { title: "Group Policy sets the inbound default", text: "Group Policy decides the default inbound action here, so this wizard cannot change it." },
  runtime_differs: { title: "The running firewall differs from its saved settings", text: "Reload or save the firewall settings on the computer so they match, then preview again." },
  virtual_networks: { title: "Virtual networks need your acknowledgement", text: "This computer hosts virtual networks (bridges). Turning off their DHCP and DNS access can cut off its guests. Tick the acknowledgement to go on." },
  not_available: { title: "Not available", text: "The firewall policy is not available for this kind of computer." },
  no_policy: { title: "No kept policy", text: "This computer has no kept policy to take away." },
  confirm: { title: "Type the computer's name", text: "Type the computer's name exactly to confirm." },
  preview_timeout: { title: "The computer has not answered", text: "The preview did not come back in time. Check that the computer is online, then try again." },
};

export function refusalText(code: string, message: string): { title: string; text: string } {
  // The server answers a missing virtual-network acknowledgement with the same code as unread rules.
  const known = REFUSALS[code === "unacknowledged_rules" && /virtual network/i.test(message) ? "virtual_networks" : code];
  if (known) return known;
  return { title: "Not applied", text: message || "The computer or the server refused the change." };
}
