// Reads one stored secret (a credential, an SSH key, a CA backup's password): asks why, takes the second factor through
// the console's step-up dialog, and records the read. A revealed secret is held in this component's state only, is hidden
// after 30 seconds, and is dropped when the dialog closes, the tab is hidden or the page is left. Copy writes it to the
// clipboard and never renders it.

import { useCallback, useEffect, useRef, useState, type FormEvent } from "react";
import { api } from "../../api/client";
import { Dialog } from "../Dialog";
import { useToast } from "../Toast";
import { Alert, Button, InlineError, TextField } from "../ui";

/** How long a revealed secret stays on the page. */
export const REVEAL_SECONDS = 30;

// The last reason typed in this tab, offered again: kept in memory only, never in browser storage.
let lastReason = "";

/** Asks why, then reads the secret: shown for 30 seconds, or written to the clipboard and never rendered. */
export function RevealSecretDialog({ credential, purpose, onClose }: { credential: { id: string; name: string }; purpose: "reveal" | "copy"; onClose: () => void }) {
  const toast = useToast();
  const [reason, setReason] = useState(lastReason);
  const [secret, setSecret] = useState<string | null>(null);
  const [left, setLeft] = useState(REVEAL_SECONDS);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<unknown>(null);
  // The secret waits here only when the browser refused a clipboard write that did not follow a click closely.
  const [copyNow, setCopyNow] = useState<string | null>(null);
  const drop = useRef<() => void>(() => {});
  drop.current = () => {
    setSecret(null);
    setCopyNow(null);
  };

  const read = useCallback(async () => {
    setPending(true);
    setError(null);
    lastReason = reason;
    try {
      const res = await api.post<{ secret: string }>(`/credentials/${credential.id}/secret`, { purpose, reason });
      if (purpose === "reveal") {
        setSecret(res.secret);
        setLeft(REVEAL_SECONDS);
      } else {
        try {
          await navigator.clipboard.writeText(res.secret);
          toast.success("Copied. It stays on the clipboard until you copy something else.");
          onClose();
        } catch {
          setCopyNow(res.secret);
        }
      }
    } catch (e) {
      setError(e);
    } finally {
      setPending(false);
    }
  }, [credential.id, purpose, reason, onClose, toast]);

  useEffect(() => {
    if (secret === null) return;
    const t = window.setInterval(() => setLeft((s) => s - 1), 1000);
    return () => window.clearInterval(t);
  }, [secret]);
  useEffect(() => {
    if (secret !== null && left <= 0) setSecret(null);
  }, [left, secret]);
  useEffect(() => {
    const gone = () => drop.current();
    const hidden = () => {
      if (document.visibilityState === "hidden") gone();
    };
    window.addEventListener("pagehide", gone);
    document.addEventListener("visibilitychange", hidden);
    return () => {
      window.removeEventListener("pagehide", gone);
      document.removeEventListener("visibilitychange", hidden);
      gone();
    };
  }, []);

  const submit = (e: FormEvent) => {
    e.preventDefault();
    void read();
  };
  return (
    <Dialog
      open
      onClose={onClose}
      size="sm"
      title={purpose === "reveal" ? `Show the secret of ${credential.name}` : `Copy the secret of ${credential.name}`}
      description="Your second factor is asked for, and who read it, when and why is recorded."
    >
      {secret !== null ? (
        <div>
          <p className="mb-1 text-xs text-muted">Hidden in {left} seconds.</p>
          <output aria-label="Secret" className="block break-all rounded border border-line bg-raised p-2 font-mono text-sm select-all">
            {secret}
          </output>
          <div className="mt-3 flex gap-2">
            <Button onClick={() => setSecret(null)}>Hide now</Button>
            <Button variant="primary" onClick={onClose}>
              Done
            </Button>
          </div>
        </div>
      ) : copyNow !== null ? (
        <div>
          <Alert tone="info">Your browser wants a click to copy. Press the button to put it on the clipboard.</Alert>
          <div className="mt-3 flex gap-2">
            <Button
              variant="primary"
              onClick={() => {
                void navigator.clipboard.writeText(copyNow).then(
                  () => {
                    toast.success("Copied.");
                    onClose();
                  },
                  () => setError(new Error("Your browser would not copy it. Use Show instead.")),
                );
              }}
            >
              Copy now
            </Button>
            <Button onClick={onClose}>Cancel</Button>
          </div>
        </div>
      ) : (
        <form onSubmit={submit} className="flex flex-col gap-3">
          <TextField label="Why do you need it?" hint="For example the ticket and the change. At most 200 characters." value={reason} onChange={(e) => setReason(e.target.value)} maxLength={200} required autoFocus />
          <InlineError error={error} fields={["reason", "purpose"]} />
          <div className="flex gap-2">
            <Button type="submit" variant="primary" loading={pending} disabled={reason.trim() === ""}>
              {purpose === "reveal" ? "Show" : "Copy"}
            </Button>
            <Button type="button" onClick={onClose}>
              Cancel
            </Button>
          </div>
        </form>
      )}
    </Dialog>
  );
}
