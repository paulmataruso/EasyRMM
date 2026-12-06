import type { SessionKind } from "./contract.gen";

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

/** The only streams the viewer will open: the relay's browser stream of one session, on this server. */
const STREAM_PATH = /^\/api\/v1\/hyperv\/relay\/[0-9A-Za-z-]+\/stream$/;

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
