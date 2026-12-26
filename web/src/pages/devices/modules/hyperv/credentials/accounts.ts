import { api } from "../../../../../api/client";
import { useApi, useApiMutation } from "../../../../../api/hooks";
import type { Device, RdpCredential, RdpCredentialInput, RdpCredentialList } from "../../../../../api/types";
import { rdpCredentialsPath } from "../../../RdpCredentials";

/** Where an account is kept, from the lowest: the computer itself, its group, its site, its organization. */
export type Level = "device" | "group" | "site" | "organization";
/** What it signs in to: a Hyper-V host (a VM's console) or a virtual machine or other Windows computer (remote desktop). */
export type Purpose = "host" | "guest";
/** Personal ("user") or shared with everyone who may use the level's accounts ("shared"). */
export type AccountScope = "user" | "shared";

export const PURPOSE_TITLE: Record<Purpose, string> = { host: "Host account", guest: "Guest account" };
/** The title of the card that holds one purpose's accounts, on the Credentials tab and a group's page. */
export const PURPOSE_CARD: Record<Purpose, string> = { guest: "Remote desktop accounts", host: "Hyper-V host accounts" };
export const PURPOSE_HINT: Record<Purpose, string> = {
  host: "Signs in to the Hyper-V host for a VM's console. Without one, the console makes a temporary account on the host.",
  guest: "Signs in to the virtual machines and Windows computers for remote desktop. Without one, remote desktop asks for a user name and password.",
};
export const LEVEL_TITLE: Record<Level, string> = { device: "This computer", group: "Group", site: "Site", organization: "Organization" };

/** An account as the API shows it: never the password. */
export interface AccountRow {
  id: string;
  level: Level;
  levelName: string;
  purpose: Purpose;
  scope: AccountScope;
  label: string;
  domain: string;
  username: string;
  unused?: boolean;
  /** The one of its slot (level, purpose, personal or shared) that is used when nobody chooses (ADR-0126). */
  isDefault?: boolean;
  lastUsedAt?: string | null;
}

export interface AccountForm {
  label: string;
  domain: string;
  username: string;
  password: string;
}

/** What one level offers the editor: its accounts, what the person may do, and the calls that change them. */
export interface LevelSource {
  level: Level;
  name: string;
  purposes: Purpose[];
  rows: AccountRow[];
  pending: boolean;
  error: unknown;
  sharedEnabled: boolean;
  canSave: boolean;
  canManageShared: boolean;
  /** The store keeps one account for each scope (a computer's own credentials): no second one, and an edit replaces it. */
  single?: boolean;
  /** Adds an account, or with `current` changes that one; an empty password keeps the saved one (not in a `single` store). */
  save: (purpose: Purpose, scope: AccountScope, form: AccountForm, current?: AccountRow) => Promise<unknown>;
  setDefault?: (row: AccountRow) => Promise<unknown>;
  remove: (row: AccountRow) => Promise<unknown>;
  saving: boolean;
  saveError: unknown;
}

interface AccountsPage {
  accounts: AccountRow[];
  sharedEnabled: boolean;
  canSave: boolean;
  canManageShared: boolean;
  canUseShared: boolean;
}

const ACCOUNTS = "/saved-accounts";
const REFRESH = [ACCOUNTS, "/devices", "/audit"];

/** The accounts of an organization, a site or a group (GET /saved-accounts), and the calls that save and delete them. */
export function useLevelSource(level: Exclude<Level, "device">, id: string, name: string): LevelSource {
  const q = useApi<AccountsPage>(ACCOUNTS, { level, targetId: id });
  const save = useApiMutation((v: { purpose: Purpose; scope: AccountScope; form: AccountForm; current?: AccountRow }) =>
    v.current
      ? api.put(`${ACCOUNTS}/${v.current.id}`, v.form)
      : api.put(ACCOUNTS, { level, targetId: id, purpose: v.purpose, scope: v.scope, ...v.form }), { invalidate: REFRESH });
  const setDefault = useApiMutation((row: AccountRow) => api.put(`${ACCOUNTS}/${row.id}/default`, {}), { invalidate: REFRESH });
  const remove = useApiMutation((row: AccountRow) => api.del(`${ACCOUNTS}/${row.id}`), { invalidate: REFRESH });
  return {
    level,
    name,
    purposes: ["host", "guest"],
    rows: q.data?.accounts ?? [],
    pending: q.isPending,
    error: q.error,
    sharedEnabled: q.data?.sharedEnabled ?? false,
    canSave: q.data?.canSave ?? false,
    canManageShared: q.data?.canManageShared ?? false,
    save: (purpose, scope, form, current) => save.mutateAsync({ purpose, scope, form, current }),
    setDefault: (row) => setDefault.mutateAsync(row),
    remove: (row) => remove.mutateAsync(row),
    saving: save.isPending,
    saveError: save.error,
  };
}

/**
 * The computer's own credentials (the device-level store of ADR-0079) as the first level of the chain. For a Hyper-V host only
 * the ones marked for consoles count as host accounts; there is no guest account at the host itself.
 */
export function useDeviceSource(device: Device): LevelSource {
  const path = rdpCredentialsPath(device.id);
  const q = useApi<RdpCredentialList & { canUseShared?: boolean; sharedEnabled?: boolean }>(path);
  const save = useApiMutation(
    async (v: { scope: AccountScope; form: AccountForm }) => {
      const input: RdpCredentialInput = { ...v.form, ...(v.scope === "shared" ? { scope: "device" } : {}) };
      const saved = await api.put<RdpCredential>(path, input);
      await api.put(`${path}/${saved.id}/vm-console`, { allowed: true });
      return saved;
    },
    { invalidate: [path, ...REFRESH] },
  );
  const remove = useApiMutation((row: AccountRow) => api.del(`${path}/${row.id}`), { invalidate: [path, ...REFRESH] });
  const rows: AccountRow[] = (q.data?.credentials ?? [])
    .filter((c) => c.allowedForVmConsole)
    .map((c) => ({ id: c.id, level: "device", levelName: device.name, purpose: "host", scope: c.scope === "device" ? "shared" : "user", label: c.label, domain: c.domain, username: c.username, unused: c.unused, lastUsedAt: c.lastUsedAt }));
  return {
    level: "device",
    name: device.name,
    purposes: ["host"],
    single: true,
    rows,
    pending: q.isPending,
    error: q.error,
    sharedEnabled: q.data?.sharedEnabled ?? false,
    canSave: true,
    canManageShared: q.data?.canManageShared ?? false,
    save: (_purpose, scope, form) => save.mutateAsync({ scope, form }),
    remove: (row) => remove.mutateAsync(row),
    saving: save.isPending,
    saveError: save.error,
  };
}

/** One account that would sign in to a computer, in the order the server found it (GET /devices/:id/saved-accounts/resolve). */
export interface Candidate {
  id: string;
  level: Level;
  levelName: string;
  scope: AccountScope | "device";
  label: string;
  domain: string;
  username: string;
  isDefault?: boolean;
}

/** The accounts that can sign in to this computer for a purpose, in the server's order. The first is used when nobody chooses. */
export function useResolved(deviceId: string, purpose: Purpose) {
  return useApi<{ candidates: Candidate[] }>(`/devices/${deviceId}/saved-accounts/resolve`, { purpose });
}

export function accountText(a: { domain: string; username: string }): string {
  return a.domain ? `${a.domain}\\${a.username}` : a.username;
}
