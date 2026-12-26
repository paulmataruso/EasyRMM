import { useState, type FormEvent } from "react";
import { useAuth } from "../../auth/AuthContext";
import { Alert, Button, SelectField } from "../../components/ui";
import { accountText, type Candidate, type Purpose } from "./modules/hyperv/credentials/accounts";

/** The value of the choice that names no saved account. */
const TYPE = "type";

function storageKey(user: string, deviceId: string, purpose: Purpose) {
  return `easyrmm.account.${user}.${deviceId}.${purpose}`;
}

/** The id of the account this person last connected with on this computer. Only the id is kept, and only in this browser. */
function lastUsed(key: string): string | null {
  try {
    return window.localStorage.getItem(key);
  } catch {
    return null;
  }
}

function remember(key: string, id: string) {
  try {
    window.localStorage.setItem(key, id);
  } catch {
    // Private browsing or a full store: the next time starts from the first account.
  }
}

/**
 * The account shown first (ADR-0126): the default of the first slot, when the first account is one; else (a computer's own
 * credential, which has no default mark) the one last used here, if it still applies; else the first.
 */
export function preselected(candidates: Candidate[], last: string | null): string {
  const first = candidates[0];
  if (!first) return TYPE;
  if (first.isDefault) return first.id;
  return candidates.find((c) => c.id === last)?.id ?? first.id;
}

function whereFrom(c: Candidate): string {
  const place = c.level === "device" ? "this computer" : `${c.level} ${c.levelName}`;
  return `${place}, ${c.scope === "user" ? "only you" : "shared"}${c.isDefault ? ", default" : ""}`;
}

/**
 * The one question before a remote desktop session in the browser (ADR-0126): which saved account to sign in with, or to
 * type one. It lists every account that applies to the computer, in the server's order. Shown only when there is one to
 * choose; no password is here, and a saved account is named to the server by its id.
 */
export function AccountChooser({ candidates, deviceId, purpose, typeHint, onSaved, onTyped }: {
  candidates: Candidate[];
  /** The computer the account signs in to, for what was last used on it. */
  deviceId: string;
  purpose: Purpose;
  /** What happens after "Type an account". */
  typeHint: string;
  onSaved: (id: string) => void;
  onTyped: () => void;
}) {
  const { session } = useAuth();
  const key = storageKey(session?.user.id ?? "", deviceId, purpose);
  const [picked, setPicked] = useState<string | null>(null);
  const value = picked ?? preselected(candidates, lastUsed(key));
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (value === TYPE) {
      onTyped();
      return;
    }
    remember(key, value);
    onSaved(value);
  };
  return (
    <div className="flex h-full items-center justify-center p-4">
      <form aria-label="How to sign in" onSubmit={submit} className="flex w-full max-w-lg flex-col gap-3 rounded-lg border border-line bg-surface p-4">
        <SelectField label="Account" value={value} onChange={(e) => setPicked(e.target.value)} autoFocus>
          {candidates.map((c) => (
            <option key={c.id} value={c.id}>
              {c.label} · {accountText(c)} · {whereFrom(c)}
            </option>
          ))}
          <option value={TYPE}>Type an account</option>
        </SelectField>
        <Alert tone="info">
          {value === TYPE ? typeHint : "A saved account asks for your passkey or authenticator code if you have not confirmed it is you in the last 5 minutes."}
        </Alert>
        <div className="flex justify-end pt-1">
          <Button type="submit" variant="primary">
            Connect
          </Button>
        </div>
      </form>
    </div>
  );
}
