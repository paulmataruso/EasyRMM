import { useMutation, useQueryClient } from "@tanstack/react-query";
import { useApi } from "../../../api/hooks";
import { useKeystoreReadiness, type KeystoreReadiness } from "../../../components/keystore/useKeystoreReadiness";
import { failureText, runWinmod, useWinmodRead, type WinmodOutcome } from "../modules/winmod";
import { SETTINGS, SSH_FAILURES, act, type SettingDef, type SshApplied, type SshBackup, type SshSetting } from "./sshTypes";

/** A read of the computer's sshd, kept fresh while the tab is open (the shared module read, ADR-0073 section 5). */
export function useSshRead<T>(deviceId: string, action: string, params: Record<string, unknown> = {}, enabled = true) {
  return useWinmodRead<T>(deviceId, act(action), params, enabled);
}

/** Text for a failure of the module: its own wording first, the action's message otherwise. */
export function sshFailureText(f: { code: string; message: string }): string {
  return SSH_FAILURES[f.code] ?? failureText(f);
}

export interface SshRun {
  /** The action without the module prefix: "authkey_add". */
  action: string;
  params?: Record<string, unknown>;
  /** The typed confirmation of a destructive action: the subject after "<action>:". */
  confirm?: string;
}

/**
 * Runs one action of the module and resolves with its data. A step-up the server asks for is handled by the API client.
 * A change the computer refused (its state is "refused") throws with its reason. A successful run drops the tab's reads,
 * the computer's list of changes (the banner) and its key backups.
 */
export function useSshRun(deviceId: string) {
  const client = useQueryClient();
  return useMutation<unknown, Error, SshRun>({
    mutationFn: async ({ action, params = {}, confirm }) => {
      const full = act(action);
      const out: WinmodOutcome<unknown> = await runWinmod<unknown>(deviceId, full, params, confirm ? `${full}:${confirm}` : undefined);
      if (out.failure) throw new Error(sshFailureText(out.failure));
      if (out.lost) throw new Error(out.lost);
      const change = (out.data as Partial<SshApplied> | null)?.change;
      if (change?.state === "refused") throw new Error(SSH_FAILURES[change.reason ?? ""] ?? `The computer refused the change${change.reason ? ` (${change.reason})` : ""}.`);
      return out.data;
    },
    onSettled: () => {
      void client.invalidateQueries({ queryKey: ["winmod", deviceId], predicate: (q) => String(q.queryKey[2]).startsWith("linux_ssh.") });
      void client.invalidateQueries({ queryKey: ["devices", deviceId, "changes"] });
      void client.invalidateQueries({ queryKey: ["devices", deviceId, "ssh-keys"] });
    },
  });
}

/**
 * The keys of this computer the keystore holds (host keys and key pairs backed up), newest first. With `organization`, the
 * ones of the other computers of the organization too, for a restore onto a rebuilt computer.
 */
export function useSshBackups(deviceId: string, organization = false, enabled = true) {
  return useApi<{ keys: SshBackup[] }>(`/devices/${deviceId}/ssh-keys`, organization ? { scope: "organization" } : undefined, { enabled });
}

/** What the keystore allows for this computer's organization; undefined while it is read. */
export function useSshKeystore(organizationId: string): KeystoreReadiness | undefined {
  return useKeystoreReadiness(organizationId).data;
}

// ---- requests ---------------------------------------------------------------------------------------------------------
// The module's requests, one builder each, so that the catalogue's parameter names (server/internal/winmod/linuxssh/actions.go)
// are written once. testdata/sshcontract/console_requests.json holds what each builder gives; the server's test checks
// it against the catalogue and this side's test checks the builders against it.

export const requests = {
  configPreview: (opId: string, changes: Record<string, unknown>): SshRun => ({ action: "config_preview", params: { opId, ...changes } }),
  configApply: (opId: string, computer: string, changes: Record<string, unknown>): SshRun => ({ action: "config_apply", params: { opId, computer, ...changes }, confirm: computer }),
  serviceRestart: (computer: string): SshRun => ({ action: "service_restart", params: { computer }, confirm: computer }),
  authKeyAdd: (user: string, key: string): SshRun => ({ action: "authkey_add", params: { user, key }, confirm: user }),
  authKeyRemove: (user: string, keyId: string): SshRun => ({ action: "authkey_remove", params: { user, keyId }, confirm: user }),
  hostKeyBackup: (): SshRun => ({ action: "hostkey_backup" }),
  /** A host key is made again as the same kind of key at the same place. */
  hostKeyRegenerate: (opId: string, computer: string, path: string): SshRun => ({ action: "hostkey_regenerate", params: { opId, computer, path }, confirm: computer }),
  hostKeyRestore: (opId: string, computer: string, keyId: string): SshRun => ({ action: "hostkey_restore", params: { opId, computer, keyId }, confirm: computer }),
  userKeyGenerate: (user: string, type: string, bits: number | undefined, backup: boolean): SshRun => ({
    action: "userkey_generate",
    params: { user, type, ...(bits === undefined ? {} : { bits }), backup },
    confirm: user,
  }),
  /** name is the key pair's file name: the last part of its path. */
  userKeyBackup: (user: string, path: string): SshRun => ({ action: "userkey_backup", params: { user, name: path.slice(path.lastIndexOf("/") + 1) } }),
  userKeyRestore: (user: string, keyId: string): SshRun => ({ action: "userkey_restore", params: { user, keyId }, confirm: user }),
};

// ---- settings --------------------------------------------------------------------------------------------------------

/** The effective value of every setting the console changes, as the form shows it. */
export function currentValues(settings: SshSetting[]): Record<string, string> {
  const by = new Map<string, string[]>();
  for (const s of settings) {
    const k = s.name.toLowerCase();
    by.set(k, [...(by.get(k) ?? []), s.value]);
  }
  const out: Record<string, string> = {};
  for (const d of SETTINGS) {
    const v = by.get(d.sshd.toLowerCase()) ?? [];
    out[d.name] = d.sshd === "Port" || d.sshd === "ListenAddress" ? v.join(",") : (v[0] ?? "");
  }
  return out;
}

/** Where each setting is set: the file of its effective line, "" for sshd's default. */
export function sources(settings: SshSetting[]): Record<string, string> {
  const out: Record<string, string> = {};
  for (const d of SETTINGS) {
    const files = settings.filter((s) => s.name.toLowerCase() === d.sshd.toLowerCase()).map((s) => s.source ?? "");
    out[d.name] = [...new Set(files.filter(Boolean))].join(", ");
  }
  return out;
}

/** The "default" choice removes the setting from EasyRMM's file. */
export const REMOVE = "default";

/** The parameters of the settings the person changed: only those, with numbers as numbers. */
export function changedSettings(initial: Record<string, string>, form: Record<string, string>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const d of SETTINGS) {
    const now = form[d.name] ?? "";
    if (now === (initial[d.name] ?? "")) continue;
    out[d.name] = d.kind === "int" && now !== REMOVE ? Number(now) : now;
  }
  return out;
}

/** What is wrong with a value, in words, or null. */
export function settingError(d: SettingDef, value: string): string | null {
  if (d.kind !== "int" || value === REMOVE) return null;
  if (!/^\d+$/.test(value)) return "Give a whole number.";
  const n = Number(value);
  if ((d.min !== undefined && n < d.min) || (d.max !== undefined && n > d.max)) return `From ${d.min} to ${d.max}.`;
  return null;
}
