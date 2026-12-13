import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { Link, useParams, useSearchParams } from "react-router";
import { Keyboard, Maximize, Minimize, MonitorOff, Percent, ShieldAlert, TextCursorInput, Unplug } from "lucide-react";
import { Alert, Button, buttonClasses, Spinner, Textarea } from "../../../../../components/ui";
import { GuacViewer, type GuacViewerHandle } from "../../../../../remote/guac/GuacViewer";
import { closeInfo, type CloseInfo } from "../../../../../remote/guac/closeCodes";
import { RelayTunnel, type GuacTunnel } from "../../../../../remote/guac/tunnel";
import { textLength, TYPE_TEXT_LIMIT } from "../../../../../remote/guac/typeText";
import { useFullscreen } from "../../../RemoteSessionPage";
import { inSessionWindow } from "../../../sessionWindow";
import { CLOSE_REASONS, LIMITS, SESSION_KINDS, type SessionKind } from "./contract.gen";
import { isTempFallback, writeNoTemp } from "./tempAccount";
import { OPENING_TEXT, STILL_OPENING_TEXT } from "./useOpenSession";
import { isStreamPath, type ConsoleMode } from "./viewerLink";

/** What the viewer holds of an opened session: the part of the server's answer (`OpenSessionResult`) it needs. */
export interface OpenedSession {
  sessionId: string;
  streamPath: string;
  ticket: string;
  /** When the session reaches its hard maximum (ISO time); a link carries it in `endsAt`. */
  endsAt?: string;
  /** A console's mode as the server opened it; the header says it. */
  mode?: ConsoleMode;
}

type Phase = { name: "connecting" } | { name: "open" } | { name: "closed"; info: CloseInfo };

const MODE_HELP: Record<ConsoleMode, string> = {
  enhanced: "Hyper-V's enhanced session: you sign in inside the virtual machine, and its display follows the size this window had when it opened.",
  basic: "Hyper-V's basic session: the virtual machine's own display, at the size its video has, shown at the best fit and centred. Turn on the host's enhanced session mode to get a display that fills the window.",
};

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
 * A session that ends stays ended: a new one is opened from the virtual machine's menu, which asks for the account and
 * the step-up the server requires of every open (the page never holds either).
 */
export function ConsoleSessionPage({ tunnelFactory = relayTunnel, launched, onEnded, endedActions, fellBack = false }: {
  tunnelFactory?: TunnelFactory;
  /** A session this window opened itself (the one-click launch): it is used instead of a ticket in the address. */
  launched?: OpenedSession;
  /** Told when the session ended, with what ended it, so the launch can ask for another account. */
  onEnded?: (info: CloseInfo, opened: boolean) => void;
  /** This basic session replaced an enhanced one that could not start: the header says so. */
  fellBack?: boolean;
  /** Buttons beside "Close window" on the ended panel (Try again, Use another account). */
  endedActions?: ReactNode;
}) {
  const { sessionId = "" } = useParams();
  const [params] = useSearchParams();
  const kindParam = params.get("kind") ?? "";
  const kind: SessionKind | null = (SESSION_KINDS as readonly string[]).includes(kindParam) ? (kindParam as SessionKind) : null;
  const device = params.get("device") ?? "";
  const vmName = params.get("vm") ?? "the virtual machine";
  const host = params.get("host") ?? "";
  const account = params.get("account") ?? "";
  const endsAt = launched?.endsAt ?? params.get("endsAt") ?? "";
  const streamParam = params.get("stream") ?? "";

  // The ticket is read once from the fragment and removed; a reload has none and says so.
  const [session] = useState<OpenedSession | null>(() => {
    if (launched) return launched;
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

  // The open takes most of its time before the first frame (the host proves the target, then guacd signs in: 7 to 9 seconds
  // on the test host). The page says so, and gives up a little after the server's own limit if no word comes at all.
  const connecting = phase.name === "connecting" && session !== null;
  const waited = useWaited(connecting);
  const setupCode = CLOSE_REASONS.find((r) => r.reason === "setup_timeout")?.ws ?? 4012;
  useEffect(() => {
    if (connecting && waited >= LIMITS.setupSeconds + 10) setPhase({ name: "closed", info: closeInfo(setupCode, false) });
  }, [connecting, waited, setupCode]);

  const onClosed = useCallback(
    (info: CloseInfo) => {
      // The host could not make the temporary account: the console dialog opens on its account form next time.
      if (info.refusal && isTempFallback(info.refusal) && device) writeNoTemp(device, info.refusal);
      setPhase({ name: "closed", info });
      onEnded?.(info, openedRef.current);
    },
    [device, onEnded],
  );
  const openedRef = useRef(false);
  const onConnected = useCallback(() => {
    openedRef.current = true;
    setPhase({ name: "open" });
  }, []);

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
          {kind === "console" && session?.mode && (
            <p className="truncate text-xs text-muted" title={MODE_HELP[session.mode]}>
              {session.mode === "enhanced" ? "Enhanced session: the display has the window's size" : `Basic session: the display has the virtual machine's own size${fellBack ? " (the enhanced session could not start)" : ""}`}
            </p>
          )}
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
            <GuacViewer ref={viewer} key={session.sessionId} tunnel={tunnel} ticket={session.ticket} fit={fit} remoteResize={kind !== "console"} onConnected={onConnected} onClosed={onClosed} />
            {phase.name === "connecting" && (
              <div className="absolute inset-0 flex flex-col items-center justify-center gap-2 bg-canvas">
                <Spinner label={`Connecting to ${vmName}…`} />
                <p className="text-sm text-muted" role="status">{waited >= 15 ? STILL_OPENING_TEXT : OPENING_TEXT}</p>
              </div>
            )}
            {phase.name === "closed" && (
              <div className="absolute inset-0 bg-canvas">
                <Stopped
                  icon={phase.info.canRetry ? <Unplug className="size-8" aria-hidden /> : <ShieldAlert className="size-8" aria-hidden />}
                  title="The session has ended"
                  popup={popup}
                  device={device}
                  actions={endedActions}
                >
                  {phase.info.message}
                  {phase.info.canRetry && !endedActions && " Open the virtual machine again from its menu in the console to start a new session."}
                </Stopped>
              </div>
            )}
          </>
        )}
      </div>
    </div>
  );
}

function Stopped({ icon, title, children, popup, device, actions }: {
  icon: ReactNode;
  title: string;
  children: ReactNode;
  popup: boolean;
  device: string;
  actions?: ReactNode;
}) {
  return (
    <div className="flex h-full items-center justify-center">
      <div role="alert" className="flex max-w-md flex-col items-center gap-2 px-4 text-center">
        <div className="text-subtle">{icon}</div>
        <p className="font-medium text-fg">{title}</p>
        <p className="text-sm text-muted">{children}</p>
        <div className="mt-2 flex gap-2">
          {actions}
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

/** Whole seconds since `active` became true; 0 while it is false. */
function useWaited(active: boolean): number {
  const [seconds, setSeconds] = useState(0);
  useEffect(() => {
    if (!active) return;
    setSeconds(0);
    const start = Date.now();
    const t = window.setInterval(() => setSeconds(Math.floor((Date.now() - start) / 1000)), 1000);
    return () => window.clearInterval(t);
  }, [active]);
  return active ? seconds : 0;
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
