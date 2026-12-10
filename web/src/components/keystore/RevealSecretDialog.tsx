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

export interface RevealSecretProps {
  /** What is read: its ID (the default route's) and the name the dialog shows. */
  credential: { id: string; name: string };
  /** Show it, put it on the clipboard, or hand it to onDownload. */
  purpose: "reveal" | "copy" | "download";
  /** The route that reads it; the default is the credential's own (/credentials/:id/secret). */
  route?: string;
  /** When set the operator must type this name to read it, and it is sent as "confirm" (a library key). The body is then
   * { reason, confirm }; without it the body is { purpose, reason }. */
  typedName?: string;
  /** The response field that holds the secret (default "secret"). A response that is a bare string is the secret itself. */
  field?: string;
  /** What the secret is called in the dialog's words (default "secret"). */
  what?: string;
  /** Receives the text of a download; the dialog closes after it. */
  onDownload?: (text: string) => void;
  onClose: () => void;
}

/** Asks why (and the name, when the route wants it typed), then reads the secret: shown for 30 seconds, written to the clipboard and never rendered, or handed to a download. */
export function RevealSecretDialog({ credential, purpose, route, typedName, field = "secret", what = "secret", onDownload, onClose }: RevealSecretProps) {
  const toast = useToast();
  const [reason, setReason] = useState(lastReason);
  const [typed, setTyped] = useState("");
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
      const body = typedName !== undefined ? { reason: reason.trim(), confirm: typed } : { purpose, reason };
      const res = await api.post<unknown>(route ?? `/credentials/${credential.id}/secret`, body);
      const text = typeof res === "string" ? res : String((res as Record<string, unknown>)[field] ?? "");
      if (purpose === "download") {
        onDownload?.(text);
        onClose();
      } else if (purpose === "reveal") {
        setSecret(text);
        setLeft(REVEAL_SECONDS);
      } else {
        try {
          await navigator.clipboard.writeText(text);
          toast.success("Copied. It stays on the clipboard until you copy something else.");
          onClose();
        } catch {
          setCopyNow(text);
        }
      }
    } catch (e) {
      setError(e);
    } finally {
      setPending(false);
    }
  }, [credential.id, purpose, reason, typed, typedName, route, field, onDownload, onClose, toast]);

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

  const ready = reason.trim() !== "" && (typedName === undefined || typed === typedName);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (ready) void read();
  };
  const verb = purpose === "reveal" ? "Show" : purpose === "download" ? "Download" : "Copy";
  const label = what.charAt(0).toUpperCase() + what.slice(1);
  return (
    <Dialog
      open
      onClose={onClose}
      size={typedName === undefined ? "sm" : "md"}
      title={`${verb} the ${what} of ${credential.name}`}
      description="Your second factor is asked for, and who read it, when and why is recorded."
    >
      {secret !== null ? (
        <div>
          <p className="mb-1 text-xs text-muted">Hidden in {left} seconds.</p>
          <output aria-label={label} className="block max-h-72 overflow-auto rounded border border-line bg-raised p-2 font-mono text-sm break-all whitespace-pre-wrap select-all">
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
          {typedName !== undefined && (
            <TextField label={<>Type <strong className="font-mono text-fg">{typedName}</strong> to confirm</>} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
          )}
          <InlineError error={error} fields={["reason", "purpose", "confirm"]} />
          <div className="flex gap-2">
            <Button type="submit" variant="primary" loading={pending} disabled={!ready}>
              {verb}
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
