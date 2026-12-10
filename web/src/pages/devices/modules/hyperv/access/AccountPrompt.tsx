import { useState, type FormEvent } from "react";
import { Alert, Button, TextField } from "../../../../../components/ui";
import { PROMPT_TEXT, type TypedAccount } from "./useLaunch";

export const SAVE_ACCOUNT_LABEL = "Save this account for next time";
export const SAVE_ACCOUNT_HINT = "Kept encrypted on the server for you only. It is never shown again, here or anywhere else.";

/**
 * The one prompt of a one-click session: shown in the session's own window, and only when no saved account applies. A user
 * name and a password, and a domain for those who need one. Nothing else is asked; the host and the address are the server's.
 * The password is held only until the form is sent.
 */
export function AccountPrompt({ kind, notice, canSave, onSubmit }: {
  kind: "console" | "guest_rdp";
  notice?: string;
  /** Offer to keep the account: the person may save credentials and there is a computer to keep it for. */
  canSave: boolean;
  onSubmit: (a: TypedAccount) => void;
}) {
  const [domain, setDomain] = useState("");
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [save, setSave] = useState(false);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (!username.trim() || !password) return;
    onSubmit({ domain, username, password, save: save && canSave });
    // The form clears when it is sent: the page never keeps a password.
    setPassword("");
  };
  return (
    <div className="flex h-full items-center justify-center p-4">
      <form aria-label="Sign in" onSubmit={submit} autoComplete="off" className="flex w-full max-w-md flex-col gap-3 rounded-lg border border-line bg-surface p-4">
        {notice && <Alert tone="warn">{notice}</Alert>}
        <p className="text-sm text-muted">{PROMPT_TEXT[kind]}</p>
        <TextField label="User name" value={username} onChange={(e) => setUsername(e.target.value)} autoComplete="off" spellCheck={false} required autoFocus />
        <TextField label="Password" type="password" value={password} onChange={(e) => setPassword(e.target.value)} autoComplete="new-password" required />
        <TextField label="Domain" hint="Optional" value={domain} onChange={(e) => setDomain(e.target.value)} autoComplete="off" spellCheck={false} />
        {canSave && (
          <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" className="mt-0.5" checked={save} onChange={(e) => setSave(e.target.checked)} />
            <span>
              <span className="block font-medium text-fg">{SAVE_ACCOUNT_LABEL}</span>
              <span className="block text-xs text-muted">{SAVE_ACCOUNT_HINT}</span>
            </span>
          </label>
        )}
        <div className="flex justify-end pt-1">
          <Button type="submit" variant="primary" disabled={!username.trim() || !password}>
            Open
          </Button>
        </div>
      </form>
    </div>
  );
}
