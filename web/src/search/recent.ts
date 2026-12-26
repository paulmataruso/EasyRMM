// The last results opened in this browser, kept for each account: IDs and labels only.

import type { Item } from "./targets";

const MAX = 6;
const key = (userId: string) => `easyrmm.search.recent.${userId}`;

export function recent(userId: string): Item[] {
  try {
    const v: unknown = JSON.parse(window.localStorage.getItem(key(userId)) ?? "[]");
    return Array.isArray(v) ? (v as Item[]).filter((i) => typeof i?.id === "string" && typeof i.name === "string" && typeof i.kind === "string").slice(0, MAX) : [];
  } catch {
    return [];
  }
}

export function remember(userId: string, i: Item): void {
  // A detail may be a user name or an address: it is not kept.
  const { kind, id, name, organizationId, organizationName, siteId, siteName, deviceId, subject } = i;
  const kept: Item = { kind, id, name, organizationId, organizationName, siteId, siteName, deviceId, subject };
  try {
    window.localStorage.setItem(key(userId), JSON.stringify([kept, ...recent(userId).filter((r) => r.kind !== kind || r.id !== id)].slice(0, MAX)));
  } catch {
    // A browser that keeps nothing shows no recent results.
  }
}
