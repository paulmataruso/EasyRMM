import type { TreeNavItem } from "../../../../../components/TreeNav";
import type { AccessPart } from "./SecurityPanel";
import type { GpoReport, ReportExtension } from "./types";

/** What the right pane shows for a node of the editor's tree. */
export type View =
  | { t: "folder" }
  /** An area no supported API changes (or none built yet): the report's note, and the settings the GPO holds there. */
  | { t: "readonly"; words: string[] }
  | { t: "security"; groups: string[] }
  | { t: "access"; part: AccessPart }
  | { t: "audit" }
  | { t: "eventlog" }
  | { t: "scripts"; side: Side }
  | { t: "firewall" }
  | { t: "connection" }
  | { t: "nrpt" }
  | { t: "applocker" }
  | { t: "redirection" }
  | { t: "prefs"; side: Side }
  | { t: "admx"; scope: Scope; category: string }
  | { t: "extra"; scope: Scope }
  | { t: "registry" };

export type Scope = "computer" | "user";
export type Side = "Machine" | "User";

export interface EditorNode {
  id: string;
  label: string;
  parent: string | null;
  view: View;
  /** Words of the report extensions that hold this node's settings: the node is marked with how many it has. */
  mark?: string[];
}

/** The id of the root of the editor's tree: the GPO itself. */
export const ROOT = "";

const RO_QOS = ["qos", "quality of service"];
const RO_SOFTWARE = ["software installation", "softwareinstallation"];
const RO_WIRED = ["wired", "802.3", "lan network"];
const RO_WIRELESS = ["wireless", "802.11", "wlan"];
const RO_IPSEC = ["ip security", "ipsecurity", "ipsec"];
const RO_PUBLIC_KEY = ["public key", "publickey", "certificate services", "trusted root", "encrypting file"];
const RO_NLM = ["network list manager", "networklist"];
const RO_IE = ["remote installation", "internet explorer maintenance", "ie maintenance", "ieak"];

/** The id of the Administrative Templates node of a scope: the templates' categories hang below it. */
export const adminId = (scope: Scope) => `${scope === "computer" ? "c" : "u"}.admin`;

/** The id of one template category in the tree (the same category exists on both sides, so it carries the side). */
export const categoryId = (scope: Scope, category: string) => `${adminId(scope)}:${category}`;


/**
 * The tree of the Group Policy Management Editor, as far as the console can show it: Computer Configuration and User Configuration, each
 * with Policies (Software Settings, Windows Settings, Administrative Templates) and Preferences. Areas the console cannot change are in
 * the tree too, with the reason, as in the editor.
 */
export function editorNodes(): EditorNode[] {
  const n = (id: string, label: string, parent: string | null, view: View, mark?: string[]): EditorNode => ({ id, label, parent, view, mark });
  const f = (id: string, label: string, parent: string | null) => n(id, label, parent, { t: "folder" });
  return [
    f("c", "Computer Configuration", null),
    f("c.pol", "Policies", "c"),
    n("c.sw", "Software Settings", "c.pol", { t: "readonly", words: RO_SOFTWARE }, RO_SOFTWARE),
    f("c.win", "Windows Settings", "c.pol"),
    n("c.scripts", "Scripts (Startup/Shutdown)", "c.win", { t: "scripts", side: "Machine" }, ["script"]),
    f("c.sec", "Security Settings", "c.win"),
    f("c.sec.acct", "Account Policies", "c.sec"),
    n("c.sec.pw", "Password Policy", "c.sec.acct", { t: "security", groups: ["Account policy"] }),
    n("c.sec.lock", "Account Lockout Policy", "c.sec.acct", { t: "security", groups: ["Account lockout"] }),
    n("c.sec.krb", "Kerberos Policy", "c.sec.acct", { t: "security", groups: ["Kerberos policy"] }),
    f("c.sec.local", "Local Policies", "c.sec"),
    n("c.sec.rights", "User Rights Assignment", "c.sec.local", { t: "security", groups: ["User rights"] }),
    n("c.sec.opts", "Security Options", "c.sec.local", { t: "security", groups: ["Security options"] }),
    n("c.sec.evt", "Event Log", "c.sec", { t: "eventlog" }),
    n("c.sec.rg", "Restricted Groups", "c.sec", { t: "access", part: "groups" }),
    n("c.sec.svc", "System Services", "c.sec", { t: "access", part: "services" }),
    n("c.sec.reg", "Registry", "c.sec", { t: "access", part: "registry" }),
    n("c.sec.file", "File System", "c.sec", { t: "access", part: "file" }),
    n("c.sec.wired", "Wired Network (IEEE 802.3) Policies", "c.sec", { t: "readonly", words: RO_WIRED }, RO_WIRED),
    n("c.sec.fw", "Windows Defender Firewall with Advanced Security", "c.sec", { t: "firewall" }, ["firewall"]),
    n("c.sec.fw.cs", "Connection Security Rules", "c.sec.fw", { t: "connection" }),
    n("c.sec.nlm", "Network List Manager Policies", "c.sec", { t: "readonly", words: RO_NLM }, RO_NLM),
    n("c.sec.wl", "Wireless Network (IEEE 802.11) Policies", "c.sec", { t: "readonly", words: RO_WIRELESS }, RO_WIRELESS),
    n("c.sec.pk", "Public Key Policies", "c.sec", { t: "readonly", words: RO_PUBLIC_KEY }, RO_PUBLIC_KEY),
    n("c.sec.applocker", "Application Control Policies (AppLocker)", "c.sec", { t: "applocker" }, ["applocker"]),
    n("c.sec.ipsec", "IP Security Policies on Active Directory", "c.sec", { t: "readonly", words: RO_IPSEC }, RO_IPSEC),
    n("c.sec.audit", "Advanced Audit Policy Configuration", "c.sec", { t: "audit" }),
    n("c.qos", "Policy-based QoS", "c.win", { t: "readonly", words: RO_QOS }, RO_QOS),
    n("c.nrpt", "Name Resolution Policy", "c.win", { t: "nrpt" }),
    n(adminId("computer"), "Administrative Templates", "c.pol", { t: "admx", scope: "computer", category: "" }, ["registry"]),
    n("c.admin.extra", "Settings without a template", adminId("computer"), { t: "extra", scope: "computer" }),
    n("c.admin.reg", "Registry policies and preferences", adminId("computer"), { t: "registry" }),
    n("c.pref", "Preferences", "c", { t: "prefs", side: "Machine" }),

    f("u", "User Configuration", null),
    f("u.pol", "Policies", "u"),
    n("u.sw", "Software Settings", "u.pol", { t: "readonly", words: RO_SOFTWARE }, RO_SOFTWARE),
    f("u.win", "Windows Settings", "u.pol"),
    n("u.scripts", "Scripts (Logon/Logoff)", "u.win", { t: "scripts", side: "User" }, ["script"]),
    n("u.redir", "Folder Redirection", "u.win", { t: "redirection" }, ["redirection"]),
    n("u.pk", "Public Key Policies", "u.win", { t: "readonly", words: RO_PUBLIC_KEY }, RO_PUBLIC_KEY),
    n("u.ie", "Internet Explorer Maintenance", "u.win", { t: "readonly", words: RO_IE }, RO_IE),
    n(adminId("user"), "Administrative Templates", "u.pol", { t: "admx", scope: "user", category: "" }, ["registry"]),
    n("u.admin.extra", "Settings without a template", adminId("user"), { t: "extra", scope: "user" }),
    n("u.admin.reg", "Registry policies and preferences", adminId("user"), { t: "registry" }),
    n("u.pref", "Preferences", "u", { t: "prefs", side: "User" }),
  ];
}

/** Which side of the GPO a node of the tree is on. */
export const scopeOf = (id: string): Scope => (id.startsWith("u") ? "user" : "computer");

const text = (e: ReportExtension) => `${e.name} ${e.kind}`.toLowerCase();

/** The report's extensions on one side that hold a node's settings (any of its words in their name or kind). */
export function extensionsFor(report: GpoReport | null, scope: Scope, words: string[]): ReportExtension[] {
  if (!report) return [];
  return (scope === "computer" ? report.computer : report.user).extensions.filter((e) => words.some((w) => text(e).includes(w)));
}

/** How many settings the GPO holds in an area, for the mark beside a node of the tree. */
export function configuredCount(report: GpoReport | null, scope: Scope, words: string[]): number {
  return extensionsFor(report, scope, words).reduce((n, e) => n + e.settings.length, 0);
}

/** The tree's entries: the fixed nodes, marked with how many settings they hold, and the template categories below Administrative Templates. */
export function treeItems(nodes: EditorNode[], report: GpoReport | null, categories: TreeNavItem[]): TreeNavItem[] {
  const out: TreeNavItem[] = nodes.map((nd) => {
    const count = nd.mark ? configuredCount(report, scopeOf(nd.id), nd.mark) : 0;
    return { id: nd.id, label: nd.label, parent: nd.parent, ...(count > 0 ? { count } : {}) };
  });
  const known = new Set(categories.map((c) => c.id));
  for (const scope of ["computer", "user"] as const) {
    // A category whose parent is not in the loaded templates goes straight under Administrative Templates.
    for (const c of categories) out.push({ ...c, id: categoryId(scope, c.id), parent: c.parent && known.has(c.parent) ? categoryId(scope, c.parent) : adminId(scope) });
  }
  return out;
}

/** Splits a category node's id into its side and the template category it stands for, or null for any other node. */
export function parseCategory(id: string): { scope: Scope; category: string } | null {
  const at = id.indexOf(":");
  if (at < 0) return null;
  const head = id.slice(0, at);
  if (head !== adminId("computer") && head !== adminId("user")) return null;
  return { scope: head === adminId("user") ? "user" : "computer", category: id.slice(at + 1) };
}
