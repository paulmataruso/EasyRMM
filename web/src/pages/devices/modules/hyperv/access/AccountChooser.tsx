import type { RdpCredential } from "../../../../../api/types";
import { TextField } from "../../../../../components/ui";
import { accountOf, RdpChoiceList } from "../../../RdpCredentials";

/** What the person chose: a saved credential's id (or "" to type one) and, for a typed one, the account. */
export interface AccountValue {
  picked: string;
  domain: string;
  username: string;
  password: string;
  /** For a typed account: keep it as a saved credential, so the next time is one click. */
  save: boolean;
}

export const EMPTY_ACCOUNT: AccountValue = { picked: "", domain: "", username: "", password: "", save: false };

export const SAVE_ACCOUNT_LABEL = "Save this account for next time";
export const SAVE_ACCOUNT_HINT = "Kept encrypted on the server for you only. It is never shown again, here or anywhere else.";

/** The credential part of the open request: a saved credential, or the typed account, never both. */
export function credentialOf(v: AccountValue): { savedId?: string; domain?: string; username?: string; password?: string } {
  if (v.picked) return { savedId: v.picked };
  return { ...(v.domain.trim() ? { domain: v.domain.trim() } : {}), username: v.username.trim(), password: v.password };
}

/** The account's name for the viewer's banner and the .rdp file. Never the password. */
export function accountName(v: AccountValue, saved: RdpCredential[]): string {
  const c = saved.find((x) => x.id === v.picked);
  if (c) return accountOf(c);
  return v.domain.trim() ? `${v.domain.trim()}\\${v.username.trim()}` : v.username.trim();
}

/** Whether the account is complete enough to send. */
export function accountReady(v: AccountValue): boolean {
  return v.picked !== "" || (v.username.trim() !== "" && v.password !== "");
}

/**
 * The account chooser of the console and the guest remote desktop dialogs. It is the same choice as in a device's remote
 * desktop (`RdpChoiceList`), followed by the typed account's fields when typing is chosen. The password is held only until
 * the request is sent; the dialog clears it then.
 */
export function AccountChooser({ saved, value, onChange, typedLabel, disabled, canSave = false }: {
  saved: RdpCredential[];
  value: AccountValue;
  onChange: (v: AccountValue) => void;
  typedLabel: string;
  disabled?: boolean;
  /** Offer "save" for a typed account: the person may save credentials and there is a computer to keep it for. */
  canSave?: boolean;
}) {
  const set = (patch: Partial<AccountValue>) => onChange({ ...value, ...patch });
  return (
    <div className="flex flex-col gap-2">
      <RdpChoiceList credentials={saved} picked={value.picked} onPick={(id) => set({ picked: id })} typedLabel={typedLabel} name="hyperv-account" />
      {value.picked === "" && (
        <div className="grid gap-2 sm:grid-cols-2">
          <TextField label="Domain or host name" hint="Optional" value={value.domain} onChange={(e) => set({ domain: e.target.value })} autoComplete="off" spellCheck={false} disabled={disabled} />
          <TextField label="User name" value={value.username} onChange={(e) => set({ username: e.target.value })} autoComplete="off" spellCheck={false} required disabled={disabled} />
          <TextField label="Password" type="password" value={value.password} onChange={(e) => set({ password: e.target.value })} autoComplete="new-password" className="sm:col-span-2" required disabled={disabled} />
          {canSave && (
            <label className="flex items-start gap-2 text-sm sm:col-span-2">
              <input type="checkbox" className="mt-0.5" checked={value.save} onChange={(e) => set({ save: e.target.checked })} disabled={disabled} />
              <span>
                <span className="block font-medium text-fg">{SAVE_ACCOUNT_LABEL}</span>
                <span className="block text-xs text-muted">{SAVE_ACCOUNT_HINT}</span>
              </span>
            </label>
          )}
        </div>
      )}
    </div>
  );
}
