// What the import's steps share: the call with its state, and the request for the API key.

import { useCallback, useState, type FormEvent } from "react";
import { Alert, Button, Card, TextField } from "../../../components/ui";
import { isCode, trmmMessage } from "./api";

/**
 * One call's state, held by the page itself. TRMM calls stay out of the query cache, so nothing keeps the API key
 * once the page is gone.
 */
export function useCall<T>() {
  const [state, setState] = useState<{ data: T | undefined; error: unknown; pending: boolean }>({ data: undefined, error: null, pending: false });
  const run = useCallback(async (call: () => Promise<T>): Promise<T | undefined> => {
    setState((s) => ({ ...s, error: null, pending: true }));
    try {
      const data = await call();
      setState({ data, error: null, pending: false });
      return data;
    } catch (error) {
      setState((s) => ({ ...s, error, pending: false }));
      return undefined;
    }
  }, []);
  const reset = useCallback(() => setState({ data: undefined, error: null, pending: false }), []);
  return { ...state, run, reset };
}

/** The key the wizard holds, and how to keep or drop it. */
export interface HeldKey {
  value: string;
  set: (key: string) => void;
}

/** A call's refusal. A key TRMM refused is dropped by the caller, which asks again. */
export function CallError({ error }: { error: unknown }) {
  if (!error) return null;
  return <Alert tone="danger">{trmmMessage(error)}</Alert>;
}

/** Drops a key TRMM refused, so that the page asks for it again. */
export function dropRefused(error: unknown, key: HeldKey): void {
  if (isCode(error, "trmm_key_refused")) key.set("");
}

export function KeyField({ value, onChange, label = "TacticalRMM API key", hint }: {
  value: string;
  onChange: (v: string) => void;
  label?: string;
  hint?: string;
}) {
  return (
    <TextField
      label={label}
      type="password"
      value={value}
      onChange={(e) => onChange(e.target.value)}
      autoComplete="off"
      spellCheck={false}
      maxLength={200}
      hint={hint ?? "EasyRMM does not keep it. This page holds it while it is open."}
      required
    />
  );
}

/** Asks for the key where a step needs one and none is held. */
export function KeyPrompt({ why, onKey, error }: { why: string; onKey: (key: string) => void; error?: unknown }) {
  const [value, setValue] = useState("");
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (value.trim()) onKey(value.trim());
  };
  return (
    <Card title="Enter the API key">
      <form onSubmit={submit} className="max-w-md space-y-3">
        <p className="text-sm text-muted">{why}</p>
        <KeyField value={value} onChange={setValue} />
        <CallError error={error} />
        <Button type="submit" variant="primary" disabled={!value.trim()}>
          Continue
        </Button>
      </form>
    </Card>
  );
}
