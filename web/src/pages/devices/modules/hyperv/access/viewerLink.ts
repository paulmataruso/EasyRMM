import { API_STREAM_PATH, API_TICKET_QUERY, type SessionKind } from "./contract.gen";

/** The address of the viewer page for one Hyper-V session. */
export const VIEWER_ROUTE = "/hyperv/sessions/:sessionId";

/** What the console's VM menu knows when it opens the viewer. None of it is a secret except the ticket. */
export interface ViewerSession {
  sessionId: string;
  /** From the server's answer to opening the session: where the browser stream is. */
  streamPath: string;
  /** The one-time ticket from the same answer. */
  ticket: string;
  kind: SessionKind;
  deviceId: string;
  vmId: string;
  vmName: string;
  hostName: string;
  /** The account the session signs in with, for the banner. Never a password. */
  account?: string;
  /** When the session reaches its hard maximum (ISO time), for the two-minute warning. */
  endsAt?: string;
}

/** The only streams the viewer will open: the contract's browser stream of one session (`api.streamPath`), on this server. */
const STREAM_PATH = new RegExp("^" + API_STREAM_PATH.replace("{id}", "[0-9A-Za-z-]+").replaceAll("/", "\\/") + "$");

/** The body of the request that opens a session (A2's `relay.OpenInput`); the console's dialogs build it, the viewer never does. */
export interface OpenSessionBody {
  kind: SessionKind;
  /** Guest RDP only. */
  address?: string;
  port?: number;
  /** "port:<n>" for a port other than 3389. */
  confirm?: string;
  /** Either a saved credential or a typed one; never both. */
  credential: {
    savedId?: string;
    domain?: string;
    username?: string;
    password?: string;
    /** A console only: the host's agent makes an account for this one session. */
    temporary?: boolean;
    /** The server chooses: the saved account that applies, else a console's temporary one, else it answers `credential_needed`. */
    auto?: boolean;
    /** With `auto`: skip the temporary account, which this host has refused before. */
    noTemporary?: boolean;
  };
  size: { width: number; height: number };
  dpi: number;
  /** A console only: the basic session even when the host offers the enhanced one (the fallback when the guest cannot do it). */
  basic?: boolean;
}

/** The two console sessions: Hyper-V's enhanced one (the guest signs in, the display has the window's size) and the basic one (the VM's own display, at the size its video has). */
export type ConsoleMode = "enhanced" | "basic";

/** What opening a session answers (A2's `relay.OpenResult`). */
export interface OpenSessionResult {
  sessionId: string;
  streamPath: string;
  /** The one-time ticket, sent as the `ticket` query value of the stream (`API_TICKET_QUERY`). */
  ticket: string;
  /** When the ticket stops working. */
  expiresAt: string;
  /** The operators whose open console on this VM this one disconnects: the dialog warns before opening. */
  takesOver: string[];
  /** When the session reaches its longest allowed time (ISO time). */
  endsAt: string;
  idleMinutes: number;
  /** A console's mode; absent for a guest session. */
  mode?: ConsoleMode;
}

export { API_TICKET_QUERY };

export function isStreamPath(path: string): boolean {
  return STREAM_PATH.test(path);
}

/**
 * The path for the viewer window. The ticket rides in the fragment: a fragment is never sent to a server, so it reaches
 * neither the access log nor a proxy, and the page removes it from the address bar as soon as it has read it.
 */
export function viewerPath(s: ViewerSession): string {
  const q = new URLSearchParams({ stream: s.streamPath, kind: s.kind, device: s.deviceId, vmId: s.vmId, vm: s.vmName, host: s.hostName });
  if (s.account) q.set("account", s.account);
  if (s.endsAt) q.set("endsAt", s.endsAt);
  return `/hyperv/sessions/${encodeURIComponent(s.sessionId)}?${q.toString()}#ticket=${encodeURIComponent(s.ticket)}`;
}

/**
 * The path of a one-click session's window: the viewer's route with no session yet. The window opens the session itself
 * (LaunchedConsole), so no ticket and no account is in the address; only names for the title and the ids to open.
 */
export function launchPath(s: { kind: SessionKind; deviceId: string; vmId: string; vmName: string; hostName: string }): string {
  const q = new URLSearchParams({ open: "1", kind: s.kind, device: s.deviceId, vmId: s.vmId, vm: s.vmName, host: s.hostName });
  return `/hyperv/sessions/new?${q.toString()}`;
}
