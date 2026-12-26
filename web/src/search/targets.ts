// Where a search result leads (ADR-0141): the server names the record's kind and IDs, the console makes the link.

export type Kind =
  | "app"
  | "device"
  | "organization"
  | "site"
  | "group"
  | "script"
  | "job"
  | "alert"
  | "page"
  | "credential"
  | "reference"
  | "contact"
  | "asset"
  | "field"
  | "user";

export interface Item {
  kind: Kind;
  id: string;
  name: string;
  detail?: string;
  organizationId?: string;
  organizationName?: string;
  siteId?: string;
  siteName?: string;
  deviceId?: string;
  /** Whose a custom field's value is, as "asset:ID"; for a page of the console, its address. */
  subject?: string;
}

/** `atOrganization` says whether the person may read the organization's own documentation, where its contacts are. */
export function targetOf(i: Item, atOrganization: (organizationId: string) => boolean): string {
  const level = i.siteId ? `/sites/${i.siteId}` : `/organizations/${i.organizationId}`;
  const contacts = () => (i.organizationId && atOrganization(i.organizationId) ? `/organizations/${i.organizationId}?tab=contacts` : level);
  const assets = () => `${level}?tab=assets&q=${encodeURIComponent(i.name)}`;
  switch (i.kind) {
    case "app":
      return i.subject ?? "/";
    case "device":
      return `/devices/${i.id}`;
    case "organization":
      return `/organizations/${i.id}`;
    case "site":
      return `/sites/${i.id}`;
    case "group":
      return `/groups/${i.id}`;
    case "script":
      return `/scripts/${i.id}`;
    case "job":
      return `/jobs/${i.id}`;
    case "alert":
      return `/alerts?alert=${i.id}`;
    case "page":
      return i.deviceId ? `/devices/${i.deviceId}?tab=docs&page=${i.id}` : `${level}?tab=documentation&page=${i.id}`;
    case "credential":
    case "reference":
      return `${level}?tab=credentials`;
    case "contact":
      return contacts();
    case "asset":
      return i.deviceId ? `/devices/${i.deviceId}?tab=asset` : assets();
    case "field":
      if (i.subject?.startsWith("contact:")) return contacts();
      return i.subject?.startsWith("asset:") ? `${level}?tab=assets` : level;
    case "user":
      return `/users/${i.id}`;
  }
}

/** Where the person is, from the address: the server finds its organization. */
export function contextOf(pathname: string, search: string): Record<string, string> {
  const p = new URLSearchParams(search);
  for (const [base, name] of [
    ["organizations", "organizationId"],
    ["sites", "siteId"],
    ["groups", "groupId"],
    ["devices", "deviceId"],
    ["patching/devices", "deviceId"],
  ] as const) {
    const id = new RegExp(`^/${base}/([0-9a-f]{8}-[0-9a-f-]{27})(/|$)`, "i").exec(pathname)?.[1];
    if (id) return { [name]: id };
  }
  for (const name of ["deviceId", "groupId", "siteId", "organizationId"]) {
    const id = p.get(name);
    if (id) return { [name]: id };
  }
  return {};
}
