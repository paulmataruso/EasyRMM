import type { QuickAssistSession } from "../../api/types";
import { openPathWindow } from "../devices/sessionWindow";

/** The standalone Direct viewer route for a session, carrying the computer's name so the window needs no fetch. */
export function directScreenPath(session: Pick<QuickAssistSession, "id" | "deviceName">): string {
  const base = `/quickassist/sessions/${encodeURIComponent(session.id)}/screen`;
  return session.deviceName ? `${base}?name=${encodeURIComponent(session.deviceName)}` : base;
}

/**
 * Opens a Direct session's screen in a browser window of its own (the default, ADR-0145 B1): one window per session,
 * sized and brought forward again if it is already open. Returns false when the browser blocked it.
 */
export function openDirectScreenWindow(session: Pick<QuickAssistSession, "id" | "deviceName">): boolean {
  return openPathWindow(session.id, directScreenPath(session));
}

/** Opens the screen in a new browser tab. The opener is cleared so the tab cannot reach back into the console. */
export function openDirectScreenTab(session: Pick<QuickAssistSession, "id" | "deviceName">): boolean {
  const opened = window.open(directScreenPath(session), "_blank");
  if (!opened) return false;
  opened.opener = null;
  return true;
}
