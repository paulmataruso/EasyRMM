import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { Link, useParams, useSearchParams } from "react-router";
import { Keyboard, Maximize, Minimize, MonitorOff, Percent, RotateCw, ShieldAlert, TextCursorInput, Unplug } from "lucide-react";
import { api, errorMessage } from "../../../../../api/client";
import { Alert, Button, buttonClasses, Spinner, Textarea } from "../../../../../components/ui";
import { GuacViewer, type GuacViewerHandle } from "../../../../../remote/guac/GuacViewer";
import { type CloseInfo } from "../../../../../remote/guac/closeCodes";
import { RelayTunnel, type GuacTunnel } from "../../../../../remote/guac/tunnel";
import { textLength, TYPE_TEXT_LIMIT } from "../../../../../remote/guac/typeText";
import { useFullscreen } from "../../../RemoteSessionPage";
import { inSessionWindow } from "../../../sessionWindow";
import { LIMITS, SESSION_KINDS, type SessionKind } from "./contract.gen";
import { isStreamPath } from "./viewerLink";

/** What the server answers when a session is opened (the console's VM menu does the opening; Reconnect repeats it). */
interface OpenedSession {
  sessionId: string;
  streamPath: string;
  ticket: string;
}

type Phase = { name: "connecting" } | { name: "open" } | { name: "closed"; info: CloseInfo };

/** Builds the tunnel for a stream address; tests pass one that needs no network. */
export type TunnelFactory = (url: string) => GuacTunnel;

const relayTunnel: TunnelFactory = (url) => new RelayTunnel(url);

/** The WebSocket address of a stream path on this server. */
function streamUrl(path: string): string {
  const u = new URL(path, window.location.href);
  u.protocol = u.protocol === "https:" ? "wss:" : "ws:";
  return u.toString();
}

/**
 * A Hyper-V console or guest RDP session, in a window of its own. The page never holds a credential: the server does the
 * guacd handshake, and the page only receives the one-time ticket (in the address fragment, which it removes at once).
 * A session that ends stays ended until the operator presses Reconnect, which opens a new one.
 */
export function ConsoleSessionPage({ tunnelFactory = relayTunnel }: { tunnelFactory?: TunnelFactory }) {
  const { sessionId = "" } = useParams();
  const [params] = useSearchParams();
  const kindParam = params.get("kind") ?? "";
  const kind: SessionKind | null = (SESSION_KINDS as readonly string[]).includes(kindParam) ? (kindParam as SessionKind) : null;
  const device = params.get("device") ?? "";
  const vmId = params.get("vmId") ?? "";
  const vmName = params.get("vm") ?? "the virtual machine";
  const host = params.get("host") ?? "";
  const account = params.get("account") ?? "";
  const endsAt = params.get("endsAt") ?? "";
  const streamParam = params.get("stream") ?? "";

  // The ticket is read once from the fragment and removed; a reload has none and says so.
  const [session, setSession] = useState<OpenedSession | null>(() => {
    const ticket = new URLSearchParams(window.location.hash.replace(/^#/, "")).get("ticket");
    return ticket && isStreamPath(streamParam) ? { sessionId, streamPath: streamParam, ticket } : null;
  });
  useEffect(() => {
    if (window.location.hash) window.history.replaceState(window.history.state, "", window.location.pathname + window.location.search);
  }, []);

  const [phase, setPhase] = useState<Phase>({ name: "connecting" });
  const [fit, setFit] = useState(true);
  const [typing, setTyping] = useState(false);
  const [text, setText] = useState("");
  const [reconnecting, setReconnecting] = useState(false);
  const [reconnectError, setReconnectError] = useState<unknown>(null);
  const [popup] = useState(inSessionWindow);
  const viewer = useRef<GuacViewerHandle>(null);
  const frame = useRef<HTMLDivElement>(null);
  const fullscreen = useFullscreen(frame);

  const tunnel = useMemo(() => (session ? tunnelFactory(streamUrl(session.streamPath)) : null), [session, tunnelFactory]);

  useEffect(() => {
    const previous = document.title;
    document.title = `${vmName} · EasyRMM`;
    return () => {
      document.title = previous;
    };
  }, [vmName]);

  const remaining = useRemaining(phase.name === "open" ? endsAt : "");
  const warn = remaining !== null && remaining <= LIMITS.warnSecondsBeforeEnd;

  const onClosed = useCallback((info: CloseInfo) => setPhase({ name: "closed", info }), []);
  const onConnected = useCallback(() => setPhase({ name: "open" }), []);

  // A new session needs no credential only for a console; a guest RDP session asks for the account again in the console.
  const canReopen = kind === "console" && device !== "" && vmId !== "";
  const reconnect = useCallback(() => {
    if (!canReopen) return;
    setReconnecting(true);
    setReconnectError(null);
    const el = frame.current;
    const size = { width: Math.round(el?.clientWidth || window.innerWidth), height: Math.round(el?.clientHeight || window.innerHeight) };
    api
      .post<OpenedSession>(`/hyperv/hosts/${encodeURIComponent(device)}/vms/${encodeURIComponent(vmId)}/sessions`, { kind, size, dpi: 96 })
      .then(
        (opened) => {
          setPhase({ name: "connecting" });
          setSession(opened);
          const q = new URLSearchParams(params);
          q.set("stream", opened.streamPath);
          window.history.replaceState(window.history.state, "", `/hyperv/sessions/${encodeURIComponent(opened.sessionId)}?${q.toString()}`);
        },
        (error: unknown) => setReconnectError(error),
      )
      .finally(() => setReconnecting(false));
  }, [canReopen, device, vmId, kind, params]);

  const typeNow = useCallback(() => {
    const value = text;
    // The box is emptied first: what was typed may be a password.
    setText("");
    setTyping(false);
    void viewer.current?.typeText(value).then(() => viewer.current?.focus());
  }, [text]);

  const length = textLength(text);
  const tooLong = length > TYPE_TEXT_LIMIT;
  const live = phase.name === "open";
  const closeWindow = () => window.close();

  return (
    <div className="flex h-full flex-col bg-canvas">
      <header className="flex shrink-0 flex-wrap items-center gap-x-2 gap-y-1.5 border-b border-line bg-surface px-2 py-1.5 sm:h-12 sm:flex-nowrap sm:px-3 sm:py-0">
        <div className="min-w-0 flex-1">
          <h1 className="truncate text-sm font-medium">
            {live ? "Connected to " : phase.name === "connecting" ? "Connecting to " : "Disconnected from "}
            <span className="font-semibold">{vmName}</span>
            {host && <span className="text-muted"> on {host}</span>}
            {account && live && <span className="text-muted"> as {account}</span>}
          </h1>
        </div>
        <Button size="sm" variant="ghost" icon={<Keyboard className="size-3.5" aria-hidden />} onClick={() => viewer.current?.ctrlAltDel()} disabled={!live} title="Send Ctrl+Alt+Del to the virtual machine">
          <span className="hidden md:inline">Ctrl+Alt+Del</span>
        </Button>
        <Button size="sm" variant="ghost" icon={<TextCursorInput className="size-3.5" aria-hidden />} onClick={() => setTyping((v) => !v)} disabled={!live} aria-expanded={typing} aria-controls="type-text" title="Type text into the virtual machine">
          <span className="hidden md:inline">Type text</span>
        </Button>
        <Button size="sm" variant="ghost" icon={<Percent className="size-3.5" aria-hidden />} onClick={() => setFit((v) => !v)} aria-pressed={fit} disabled={!live} title={fit ? "Show at 100%" : "Fit to the window"}>
          <span className="hidden md:inline">{fit ? "Fit" : "100%"}</span>
        </Button>
        <Button
          size="sm"
          variant="ghost"
          icon={fullscreen.active ? <Minimize className="size-3.5" aria-hidden /> : <Maximize className="size-3.5" aria-hidden />}
          onClick={fullscreen.toggle}
          disabled={!fullscreen.supported || !live}
          title={fullscreen.active ? "Leave full screen (Esc)" : "Full screen"}
        >
          <span className="hidden md:inline">{fullscreen.active ? "Exit full screen" : "Full screen"}</span>
        </Button>
        {popup ? (
          <Button size="sm" onClick={closeWindow} title="End the session and close this window">
            End<span className="hidden sm:inline"> session</span>
          </Button>
        ) : (
          <Link to={device ? `/devices/${device}` : "/devices"} className={buttonClasses("secondary", "sm")}>
            End<span className="hidden sm:inline"> session</span>
          </Link>
        )}
      </header>

      {warn && (
        <Alert tone="warn" className="m-2" title="This session is about to end">
          It reaches its longest allowed time in {formatRemaining(remaining)}. Save your work in the virtual machine.
        </Alert>
      )}

      {typing && live && (
        <section id="type-text" aria-label="Type text" className="shrink-0 border-b border-line bg-surface px-3 py-2">
          <label htmlFor="type-text-input" className="block text-xs font-medium text-muted">
            Text to type into the virtual machine
          </label>
          <Textarea
            id="type-text-input"
            value={text}
            onChange={(e) => setText(e.target.value)}
            rows={3}
            spellCheck={false}
            autoComplete="off"
            autoFocus
            aria-invalid={tooLong || undefined}
            aria-describedby="type-text-count"
            className="mt-1 font-mono"
          />
          <div className="mt-1.5 flex items-center justify-between gap-2">
            <p id="type-text-count" className={tooLong ? "text-xs text-danger" : "text-xs text-muted"}>
              {length.toLocaleString()} of {TYPE_TEXT_LIMIT.toLocaleString()} characters{tooLong ? ". Shorten it to type it." : ". It is sent as key presses and then cleared."}
            </p>
            <div className="flex gap-2">
              <Button size="sm" variant="secondary" onClick={() => { setText(""); setTyping(false); }}>
                Cancel
              </Button>
              <Button size="sm" variant="primary" onClick={typeNow} disabled={length === 0 || tooLong}>
                Type
              </Button>
            </div>
          </div>
        </section>
      )}

      <div ref={frame} className="relative min-h-0 flex-1 bg-canvas">
        {!kind || !session || !tunnel ? (
          <Stopped icon={<MonitorOff className="size-8" aria-hidden />} title="This session link has been used" popup={popup} device={device}>
            A session link works once. Open the virtual machine again from its menu in the console.
          </Stopped>
        ) : (
          <>
            <GuacViewer ref={viewer} key={session.sessionId} tunnel={tunnel} ticket={session.ticket} fit={fit} onConnected={onConnected} onClosed={onClosed} />
            {phase.name === "connecting" && (
              <div className="absolute inset-0 flex items-center justify-center bg-canvas">
                <Spinner label={`Connecting to ${vmName}…`} />
              </div>
            )}
            {phase.name === "closed" && (
              <div className="absolute inset-0 bg-canvas">
                <Stopped
                  icon={phase.info.canRetry ? <Unplug className="size-8" aria-hidden /> : <ShieldAlert className="size-8" aria-hidden />}
                  title="The session has ended"
                  popup={popup}
                  device={device}
                  onRetry={phase.info.canRetry && canReopen ? reconnect : undefined}
                  busy={reconnecting}
                  error={reconnectError}
                >
                  {phase.info.message}
                  {phase.info.canRetry && !canReopen && " Open the virtual machine again from its menu in the console to start a new session."}
                </Stopped>
              </div>
            )}
          </>
        )}
      </div>
    </div>
  );
}

function Stopped({ icon, title, children, popup, device, onRetry, busy, error }: {
  icon: ReactNode;
  title: string;
  children: ReactNode;
  popup: boolean;
  device: string;
  onRetry?: () => void;
  busy?: boolean;
  error?: unknown;
}) {
  return (
    <div className="flex h-full items-center justify-center">
      <div role="alert" className="flex max-w-md flex-col items-center gap-2 px-4 text-center">
        <div className="text-subtle">{icon}</div>
        <p className="font-medium text-fg">{title}</p>
        <p className="text-sm text-muted">{children}</p>
        {error !== undefined && error !== null && <p className="text-sm text-danger">{errorMessage(error)}</p>}
        <div className="mt-2 flex gap-2">
          {onRetry && (
            <Button variant="primary" onClick={onRetry} disabled={busy} icon={<RotateCw className="size-3.5" aria-hidden />}>
              Reconnect
            </Button>
          )}
          {popup ? (
            <Button onClick={() => window.close()}>Close window</Button>
          ) : (
            <Link to={device ? `/devices/${device}` : "/devices"} className={buttonClasses("secondary")}>
              Back to the device
            </Link>
          )}
        </div>
      </div>
    </div>
  );
}

/** Seconds until `endsAt`, counted down once a second; null when there is no time or it is not a valid time. */
function useRemaining(endsAt: string): number | null {
  const end = endsAt ? Date.parse(endsAt) : NaN;
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (Number.isNaN(end)) return;
    setNow(Date.now());
    const t = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(t);
  }, [end]);
  return Number.isNaN(end) ? null : Math.max(0, Math.ceil((end - now) / 1000));
}

function formatRemaining(seconds: number): string {
  const m = Math.floor(seconds / 60);
  const s = seconds % 60;
  return m > 0 ? `${m} min ${s} s` : `${s} s`;
}
