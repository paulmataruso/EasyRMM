import type { WinUtilApp, WinUtilCatalog, WinUtilItem, WinUtilItemRow, WinUtilItemState } from "../../api/types";
import type { Tone } from "../../components/ui";

/** How an item's state reads in the console (ADR-0109). */
export const STATE_WORDS: Record<WinUtilItemState, { label: string; tone: Tone }> = {
  on: { label: "On", tone: "ok" },
  off: { label: "Off", tone: "neutral" },
  mixed: { label: "Partly", tone: "warn" },
  unknown: { label: "Not readable", tone: "neutral" },
  failed: { label: "Failed", tone: "danger" },
};

/** What the badge of an item says: its read state, or, for an item with nothing to read, that EasyRMM applied it. */
export function itemBadge(item: WinUtilItem, row: WinUtilItemRow | undefined): { label: string; tone: Tone; title?: string } | null {
  if (!row) return null;
  if (row.state === "failed") return { ...STATE_WORDS.failed, title: row.message };
  if (row.state === "unknown") return row.applied ? { label: "Applied by EasyRMM", tone: "info", title: row.message } : null;
  if (item.kind === "combo" || item.kind === "dns") {
    return row.state === "on" && row.choice ? { label: row.choice, tone: "ok" } : STATE_WORDS[row.state];
  }
  if (item.tab === "debloat") return row.state === "on" ? { label: "Removed", tone: "ok" } : row.state === "off" ? { label: "Installed", tone: "neutral" } : STATE_WORDS[row.state];
  return STATE_WORDS[row.state];
}

export const ACTION_WORDS = {
  apply: { verb: "Apply", past: "Applying", button: "Apply" },
  undo: { verb: "Undo", past: "Undoing", button: "Undo" },
  check: { verb: "Check", past: "Checking", button: "Check" },
} as const;

export interface Selection {
  [key: string]: string;
}

/** What each chosen item allows: undo needs every one to be reversible, check every one to be checkable. */
export function allowed(items: WinUtilItem[], chosen: Selection, server: boolean) {
  const picked = items.filter((i) => i.key in chosen);
  return {
    picked,
    apply: picked.length > 0 && picked.every((i) => !server || i.servers),
    undo: picked.length > 0 && picked.every((i) => i.reversible),
    check: picked.length > 0 && picked.every((i) => i.checkable),
  };
}

/** The items of one tab, grouped under their headings in the order upstream lists them. */
export function groups(items: WinUtilItem[], tab: string): { name: string; items: WinUtilItem[] }[] {
  const out: { name: string; items: WinUtilItem[] }[] = [];
  for (const it of items) {
    if (it.tab !== tab) continue;
    let g = out.find((x) => x.name === it.group);
    if (!g) {
      g = { name: it.group, items: [] };
      out.push(g);
    }
    g.items.push(it);
  }
  // Upstream puts its caution group last; keep it there.
  return out.sort((a, b) => Number(/CAUTION/.test(a.name)) - Number(/CAUTION/.test(b.name)));
}

/** What a preset selects: the keys it names that this catalog still has, each at its default setting. */
export function presetSelection(catalog: WinUtilCatalog, name: string): Selection {
  const out: Selection = {};
  const keys = new Set(catalog.presets[name] ?? []);
  for (const it of catalog.items) {
    if (keys.has(it.key) && it.tab !== "dns") out[it.key] = it.choices?.[0]?.name ?? "";
  }
  return out;
}

/** The text of a confirmation: what will be done, in one line each. */
export function summaryLines(picked: WinUtilItem[], chosen: Selection, action: "apply" | "undo"): string[] {
  return picked.map((i) => {
    const choice = chosen[i.key];
    const how = action === "apply" && choice ? `: ${choice}` : "";
    return `${i.label}${how}`;
  });
}

export function appsByCategory(apps: WinUtilApp[], search: string, manager: "winget" | "chocolatey"): { name: string; apps: WinUtilApp[] }[] {
  const q = search.trim().toLowerCase();
  const out: { name: string; apps: WinUtilApp[] }[] = [];
  for (const a of apps) {
    if (!(manager === "winget" ? a.winget : a.choco)) continue;
    if (q && !a.name.toLowerCase().includes(q) && !a.description.toLowerCase().includes(q)) continue;
    let g = out.find((x) => x.name === a.category);
    if (!g) {
      g = { name: a.category, apps: [] };
      out.push(g);
    }
    g.apps.push(a);
  }
  return out;
}
