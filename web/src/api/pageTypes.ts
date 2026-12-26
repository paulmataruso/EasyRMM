// Documentation pages, search and stored credentials (ADR-0066, slices 1, 4 and 7).

export type PageSubject = "organization" | "site" | "device";
export type PageFormat = "markdown" | "text";

export interface DocPage {
  id: string;
  organizationId: string;
  siteId: string | null;
  deviceId: string | null;
  title: string;
  format: PageFormat;
  /** Set when one page is read, not in lists. */
  body?: string;
  section: string;
  pinned: boolean;
  restricted: boolean;
  revision: number;
  version: number;
  createdBy: string;
  updatedBy: string;
  createdAt: string;
  updatedAt: string;
  deletedAt?: string;
  canManage: boolean;
  canRestrict: boolean;
}

export interface PageInput {
  title: string;
  format: PageFormat;
  body: string;
  section: string;
  pinned: boolean;
  restricted: boolean;
  note: string;
  acknowledgeSecrets?: boolean;
}

export interface PageRevision {
  id: string;
  pageId: string;
  number: number;
  title: string;
  format: PageFormat;
  body?: string;
  sha256?: string;
  size: number;
  authorName: string;
  note: string;
  createdAt: string;
  lastSavedAt: string;
  redacted: boolean;
  current: boolean;
}

export type HitKind = "page" | "field" | "credential" | "reference";

export interface SearchHit {
  kind: HitKind;
  id: string;
  title: string;
  organizationId: string;
  siteId: string | null;
  deviceId?: string | null;
  subject?: string;
  subjectName?: string;
  section?: string;
  /** For a page, the matches sit between U+0002 and U+0003; for a field, the value. */
  excerpt?: string;
  updatedAt: string;
}

/** The last three are made by the system (SSH keys, a computer's host keys, a CA backup's password); they are not typed in. */
export type CredentialKind = "login" | "licence_key" | "wifi_key" | "bmc" | "other" | "ssh_key" | "ssh_host_key" | "ca_backup" | "ad_account";

export interface CredentialLink {
  kind: "asset" | "page";
  id: string;
  name: string;
}

/** An asset a page links to. */
export interface PageAssetRef {
  id: string;
  name: string;
  kind: string;
  siteId: string;
}

export type ReferenceManager = "1password" | "bitwarden" | "dashlane" | "devolutions" | "keeper" | "keepass" | "lastpass" | "passbolt" | "other";

/** Where a secret is kept in a password manager, never the secret (ADR-0066). */
export interface PasswordReference {
  id: string;
  organizationId: string;
  siteId: string | null;
  name: string;
  manager: ReferenceManager;
  /** The manager's name, when manager is "other". */
  managerName: string;
  vault: string;
  itemName: string;
  itemId: string;
  url: string;
  notes: string;
  assets: PageAssetRef[];
  createdBy: string;
  updatedBy: string;
  createdAt: string;
  updatedAt: string;
  canManage: boolean;
}

export interface PasswordReferenceInput {
  name: string;
  manager: ReferenceManager;
  managerName: string;
  vault: string;
  itemName: string;
  itemId: string;
  url: string;
  notes: string;
  assets: string[];
  /** Saves notes whose lines look like secrets, after the person saw which. */
  acknowledgeSecrets?: boolean;
}

/** A credential's record. The secret is never in it; the user name is empty without doc.credential_reveal. */
export interface Credential {
  id: string;
  organizationId: string;
  siteId: string | null;
  name: string;
  kind: CredentialKind;
  username: string;
  url: string;
  notes: string;
  hasSecret: boolean;
  secretSetAt: string | null;
  links: CredentialLink[];
  createdBy: string;
  updatedBy: string;
  createdAt: string;
  updatedAt: string;
  canManage: boolean;
  canReveal: boolean;
}

export interface CredentialInput {
  name: string;
  kind: CredentialKind;
  username: string;
  url: string;
  notes: string;
  /** Write-only. */
  secret?: string;
  links?: { kind: "asset" | "page"; id: string }[];
}
