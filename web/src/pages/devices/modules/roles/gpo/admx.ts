import type { TreeNavItem } from "../../../../../components/TreeNav";

// Administrative templates (ADR-0083 section 3): the types the server's template routes answer, and what the editor checks before it asks.

export interface AdmxNext {
  paths: string;
  offset: number;
}

export interface AdmxStatus {
  source: string;
  lang: string;
  languages: string[];
  langFound: boolean;
  total: number;
  listed: number;
  stored: number;
  listNext: number | null;
  next: AdmxNext | null;
  ready: boolean;
  hash: string;
}

export interface TreeNode {
  id: string;
  display: string;
  parent: string;
  direct: number;
  total: number;
}

export type PolicyState = "enabled" | "disabled" | "notConfigured";

export interface PolicyRow {
  id: string;
  display: string;
  class: "Machine" | "User" | "Both";
  category: string;
  state?: PolicyState;
}

export interface PolicyList {
  total: number;
  items: PolicyRow[];
}

export interface AdmxValue {
  type: "DWord" | "QWord" | "String" | "Delete";
  num?: number;
  str?: string;
}

export interface EnumItem {
  display: string;
  value: AdmxValue;
}

export interface Element {
  id: string;
  type: "decimal" | "longDecimal" | "text" | "boolean" | "enum" | "list" | "multiText";
  label?: string;
  required?: boolean;
  min?: number;
  max?: number;
  maxLength?: number;
  explicitValue?: boolean;
  items?: EnumItem[];
  default?: number | string | boolean;
}

export interface Policy {
  id: string;
  name: string;
  class: "Machine" | "User" | "Both";
  display: string;
  explain?: string;
  category: string;
  supportedOn?: string;
  key: string;
  valueName?: string;
  elements?: Element[];
}

export type Scope = "computer" | "user";

export interface PolicyStateOf {
  state: PolicyState;
  values?: Record<string, unknown>;
}

export interface PolicyDetail {
  policy: Policy;
  path: string;
  computer?: PolicyStateOf;
  user?: PolicyStateOf;
}

export interface AdmxOp {
  op: string;
  key: string;
  valueName?: string;
  type?: string;
  value?: string;
}

export interface Plan {
  ops: AdmxOp[];
  opsText: string;
  setting: string;
}

export interface ExtraRow {
  key: string;
  valueName: string;
  type: string;
  value: string;
}

export interface PolChange {
  key: string;
  valueName: string;
  kind: "added" | "removed" | "changed";
  before?: string;
  after?: string;
  type?: string;
  setting?: string;
}

export interface DiffResult {
  computer: PolChange[];
  user: PolChange[];
  source: string;
}

/**
 * The server's answers are read as they come, not as the types promise: an empty list may arrive as null, a category may have no
 * name or point at a parent that is not loaded. None of that may stop the browser; an item with no name shows its ID.
 */
export function policyItems(list: PolicyList | null | undefined): PolicyRow[] {
  const items: unknown = list?.items;
  return Array.isArray(items) ? (items as PolicyRow[]).filter((r) => r && typeof r.id === "string") : [];
}

/** The category tree as navigation entries: only categories that hold settings, each with a name (or its ID, noted) and its count. */
export function categoryItems(nodes: TreeNode[] | null | undefined): TreeNavItem[] {
  if (!Array.isArray(nodes)) return [];
  const known = new Set(nodes.filter((n) => n && typeof n.id === "string").map((n) => n.id));
  return nodes
    .filter((n) => n && typeof n.id === "string" && n.id !== "" && Number(n.total) > 0)
    .map((n) => {
      const nameless = typeof n.display !== "string" || n.display.trim() === "" || n.display.includes("$(");
      const orphan = !!n.parent && !known.has(n.parent);
      const notes = [nameless ? "The template gives this category no name; its ID is shown." : "", orphan ? "Its parent category is not in the loaded templates." : ""].filter(Boolean);
      return {
        id: n.id,
        label: nameless ? n.id : n.display,
        parent: n.parent || null,
        count: Number(n.total),
        note: nameless ? "no name" : undefined,
        title: [nameless ? n.id : n.display, ...notes].join(". "),
      };
    });
}

export const STATE_LABEL: Record<PolicyState, string> = { enabled: "Enabled", disabled: "Disabled", notConfigured: "Not configured" };

/** The scope a setting is edited in: its own class, or the one chosen for a setting that is both. */
export function scopeFor(p: { class: string }, chosen: Scope): Scope {
  return p.class === "Machine" ? "computer" : p.class === "User" ? "user" : chosen;
}

/** The value of each element a form starts from: what the GPO has, else the template's default. */
export function initialValues(p: Policy, have?: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const e of p.elements ?? []) {
    if (have && have[e.id] !== undefined) out[e.id] = have[e.id];
    else if (e.default !== undefined) out[e.id] = e.default;
    else if (e.type === "boolean") out[e.id] = false;
    else if (e.type === "enum") out[e.id] = 0;
    else if (e.type === "list" || e.type === "multiText") out[e.id] = [];
    else out[e.id] = "";
  }
  return out;
}

/** Why an element's value cannot be sent, or "". The server checks the same; this saves a round trip. */
export function elementError(e: Element, v: unknown): string {
  switch (e.type) {
    case "decimal":
    case "longDecimal": {
      const s = String(v ?? "").trim();
      if (!/^\d+$/.test(s)) return "Give a whole number.";
      const n = BigInt(s);
      if (e.min !== undefined && n < BigInt(e.min)) return `At least ${e.min}.`;
      if (e.max !== undefined && n > BigInt(e.max)) return `At most ${e.max}.`;
      return "";
    }
    case "text": {
      const s = String(v ?? "");
      if (e.required && s === "") return "This value is required.";
      if (e.maxLength && s.length > e.maxLength) return `At most ${e.maxLength} characters.`;
      return "";
    }
    case "list":
    case "multiText": {
      const items = Array.isArray(v) ? (v as string[]) : [];
      if (e.required && items.length === 0) return "Add at least one item.";
      if (items.length > 100) return "At most 100 items.";
      if (e.type === "multiText" && items.some((i) => i.includes("|"))) return "A line cannot hold |.";
      if (e.type === "list" && e.explicitValue && items.some((i) => !i.includes("=") || i.startsWith("="))) return "Each item is a name, =, and a value.";
      return "";
    }
    default:
      return "";
  }
}

/** The values sent for Enabled: numbers as numbers, the rest as they are. */
export function wireValues(p: Policy, values: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const e of p.elements ?? []) {
    const v = values[e.id];
    out[e.id] = e.type === "decimal" || e.type === "longDecimal" ? String(v ?? "").trim() : v;
  }
  return out;
}

export interface Affected {
  gpoId: string;
  computers: number;
  users: number;
  links: { target: string; name: string; kind: string; enabled: boolean; enforced: boolean; computers: number; users: number }[];
  siteLinks: number;
  everyone: boolean;
  applyTo: { name: string; sid: string }[];
  wmiFilter: string;
  cut: boolean;
}

export interface Modeling {
  gpos: { scope: "computer" | "user"; name: string; link: string; allowed: boolean; denied: boolean; enabled: boolean; valid: boolean }[];
}

export interface Manifest {
  source: string;
  lang: string;
  langFound: boolean;
  languages: string[];
  total: number;
  offset: number;
  next: number | null;
  files: { path: string; size: number; sha256: string }[];
}

export interface Fetched {
  source: string;
  done: number;
  files: { path: string; missing: boolean }[];
}
