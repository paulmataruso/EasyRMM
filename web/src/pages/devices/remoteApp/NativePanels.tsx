import { useEffect, useState } from "react";
import { Check, Copy, Eye, EyeOff } from "lucide-react";
import { api } from "../../../api/client";
import { useApiMutation } from "../../../api/hooks";
import { Alert, Badge, Button } from "../../../components/ui";
import { formatRelative } from "../../../lib/format";
import { fromText } from "../modules/hyperv/access/SessionsList";
import { useCountdown } from "../modules/hyperv/access/useOpenSession";
import { CERTIFICATE_NOTE, clockTime, CLIPBOARD_NOTE, PASSWORD_REACH_NOTE, REMEMBER_NOTE, withinText, RECONNECT_NOTE, type NativeShown } from "./nativeApp";

/** How long after Copy the page clears the clipboard, when it can read that the clipboard still holds the password. */
export const CLIPBOARD_CLEAR_MS = 60_000;

/** Clears the clipboard after a delay if it still holds `secret`. If the browser denies the read it does nothing. */
function scheduleClipboardClear(secret: string): void {
  window.setTimeout(() => {
    void (async () => {
      try {
        if ((await navigator.clipboard.readText()) === secret) await navigator.clipboard.writeText("");
      } catch {
        // The browser would not let the page read the clipboard: leave it alone.
      }
    })();
  }, CLIPBOARD_CLEAR_MS);
}

/**
 * The console's one-time password (ADR-0107, A8). Shown once, masked, with Show and Copy; it lives only in the state of the dialog
 * that asked for the file, so it is gone when the dialog closes or the page changes. Never stored in the browser.
 */
export function PasswordPanel({ account, password, endsAt }: { account?: string; password: string; endsAt: string }) {
  const [shown, setShown] = useState(false);
  const [copied, setCopied] = useState(false);
  const [copyFailed, setCopyFailed] = useState(false);
  const copy = async () => {
    try {
      await navigator.clipboard.writeText(password);
      setCopied(true);
      setCopyFailed(false);
      scheduleClipboardClear(password);
    } catch {
      setCopyFailed(true);
    }
  };
  const until = clockTime(endsAt);
  return (
    <section aria-label="One-time password" className="flex flex-col gap-2 rounded-md border border-line bg-raised p-3 text-sm">
      <h3 className="text-sm font-medium text-fg">One-time password</h3>
      {account && (
        <p>
          Account <span className="font-mono">{account}</span>
        </p>
      )}
      <div className="flex flex-wrap items-center gap-2">
        <output aria-label="Password" className="min-w-0 break-all rounded border border-line bg-surface px-2 py-1 font-mono text-sm">
          {shown ? password : "•".repeat(Math.min(password.length, 24))}
        </output>
        <Button size="sm" type="button" icon={shown ? <EyeOff className="size-3.5" aria-hidden /> : <Eye className="size-3.5" aria-hidden />} onClick={() => setShown((s) => !s)}>
          {shown ? "Hide" : "Show"}
        </Button>
        <Button size="sm" type="button" icon={copied ? <Check className="size-3.5" aria-hidden /> : <Copy className="size-3.5" aria-hidden />} onClick={copy}>
          {copied ? "Copied" : "Copy"}
        </Button>
      </div>
      {copyFailed && <p className="text-xs text-warn">Your browser would not copy it. Show it and type it instead.</p>}
      <p className="text-xs text-muted">This password is shown once and is not kept. {until && <>It stops working when the session ends, at the latest {until}.</>}</p>
      <p className="text-xs text-muted">{PASSWORD_REACH_NOTE}</p>
      <p className="text-xs text-muted">
        {CLIPBOARD_NOTE} {REMEMBER_NOTE}
      </p>
    </section>
  );
}

/**
 * What the dialog shows after the file is saved: the name Windows asks you to confirm, how long the file can be used, the
 * end time, and a console's password. When the file's time runs out the password is dropped from the page.
 */
export function NativeResultPanel({ shown, again, onAgain }: { shown: NativeShown; again?: boolean; onAgain?: () => void }) {
  const left = useCountdown(shown.validSeconds);
  const expired = left === 0;
  return (
    <section aria-label="The file was downloaded" className="flex flex-col gap-2">
      <Alert tone="ok" title={`${shown.fileName} was downloaded`}>
        Open it. Windows asks you to confirm <span className="font-mono">{shown.label}</span>.
      </Alert>
      {expired ? (
        <Alert tone="warn">The file is no longer valid.{again ? " Download a new one." : ""}</Alert>
      ) : (
        <p className="text-sm text-fg">Use the file within {withinText(shown.validSeconds)}.</p>
      )}
      {shown.account === undefined && <p className="text-xs text-muted">{RECONNECT_NOTE}</p>}
      {clockTime(shown.endsAt) !== "" && <p className="text-xs text-muted">The session ends at the latest at {clockTime(shown.endsAt)}.</p>}
      <p className="text-xs text-muted">{CERTIFICATE_NOTE}</p>
      {shown.password !== undefined && !expired && <PasswordPanel account={shown.account} password={shown.password} endsAt={shown.endsAt} />}
      {again && onAgain && (
        <div>
          <Button size="sm" type="button" onClick={onAgain}>
            Download a new file
          </Button>
        </div>
      )}
    </section>
  );
}

/** One row of the sessions the Remote Desktop app opened (the server's `relay.Session`). */
export interface NativeSession {
  id: string;
  operator: string;
  mine: boolean;
  clientAddress?: string | null;
  addressMismatch?: boolean;
  state: "pending" | "open" | "closed";
  createdAt: string;
  openedAt: string | null;
  closedAt: string | null;
  closeReason: string | null;
  endsAt?: string;
}

const STATE_TEXT: Record<NativeSession["state"], string> = { pending: "Waiting for the app", open: "Open", closed: "Ended" };

export const nativeSessionsPath = (deviceId: string) => `/devices/${encodeURIComponent(deviceId)}/remote-desktop-app/sessions`;
export const nativeSessionPath = (sessionId: string) => `/remote-desktop-app/sessions/${encodeURIComponent(sessionId)}`;

/** The device's sessions in the Remote Desktop app, with End for their owner or a manager (the server decides again). */
export function NativeSessionsList({ deviceId, sessions, canManage, endedText, onChanged }: {
  deviceId: string;
  sessions: NativeSession[];
  canManage: boolean;
  endedText: (reason: string | null) => string;
  onChanged: () => void;
}) {
  const [error, setError] = useState<string | null>(null);
  const end = useApiMutation((id: string) => api.del(nativeSessionPath(id)), {
    invalidate: [nativeSessionsPath(deviceId)],
    onSuccess: () => {
      setError(null);
      onChanged();
    },
  });
  // Re-render each minute so "ends" stays true while the dialog is open.
  const [, tick] = useState(0);
  useEffect(() => {
    const t = window.setInterval(() => tick((n) => n + 1), 60_000);
    return () => window.clearInterval(t);
  }, []);
  if (sessions.length === 0) return null;
  return (
    <section aria-label="Sessions in the Remote Desktop app" className="flex flex-col gap-1 border-t border-line pt-3">
      <h3 className="text-sm font-medium text-fg">Sessions in the Remote Desktop app</h3>
      {error && <p className="text-sm text-danger">{error}</p>}
      <ul className="flex flex-col gap-1">
        {sessions.map((s) => (
          <li key={s.id} className="flex flex-wrap items-center gap-2 text-sm">
            <span>
              {s.operator || "—"}
              {s.mine && <span className="text-muted"> (you)</span>}
            </span>
            <Badge tone={s.state === "open" ? "ok" : s.state === "pending" ? "info" : "neutral"} title={s.state === "closed" ? endedText(s.closeReason) : undefined}>
              {STATE_TEXT[s.state]}
            </Badge>
            <span className="text-xs text-muted">{formatRelative(s.openedAt ?? s.createdAt)}</span>
            {s.clientAddress && <span className="text-xs text-muted">{fromText(s)}</span>}
            {s.state === "closed" && <span className="text-xs text-muted">{endedText(s.closeReason)}</span>}
            {s.state !== "closed" && s.endsAt && <span className="text-xs text-muted">ends {formatRelative(s.endsAt)}</span>}
            {s.state !== "closed" && (s.mine || canManage) && (
              <Button
                size="sm"
                variant="danger-ghost"
                className="ml-auto"
                disabled={end.isPending}
                aria-label={`End the session of ${s.operator}`}
                onClick={() => end.mutate(s.id, { onError: () => setError("The session could not be ended. Try again.") })}
              >
                End
              </Button>
            )}
          </li>
        ))}
      </ul>
    </section>
  );
}
