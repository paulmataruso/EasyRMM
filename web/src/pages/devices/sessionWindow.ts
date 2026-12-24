import type { RemoteKind } from "../../api/types";

/**
 * Remote sessions can open in a browser window of their own. Each device gets one window, named after it, so
 * asking again brings that window forward instead of stacking up windows (and sessions).
 */
export const SESSION_WINDOW_PREFIX = "easyrmm-session-";

const windows = new Map<string, Window>();

export function sessionPath(deviceId: string, kind: RemoteKind): string {
  return `/devices/${encodeURIComponent(deviceId)}/remote/${kind}`;
}

/** Whether this page runs in a session window that the console opened. */
export function inSessionWindow(): boolean {
  return window.name.startsWith(SESSION_WINDOW_PREFIX);
}

/**
 * Opens a device's session in its own window, or brings its open window forward (switching it to `kind` if it shows
 * another session type). Returns false when the browser blocked the window.
 */
export function openSessionWindow(deviceId: string, kind: RemoteKind): boolean {
  return openPathWindow(deviceId, sessionPath(deviceId, kind));
}

/**
 * Opens a device's session in a new browser tab: no window features, so the browser makes a tab. Returns false when the
 * browser blocked it. The "noopener" feature is not used because with it window.open always answers null, so a blocked
 * tab could not be told apart; the opener is cleared on the new tab instead.
 */
export function openSessionTab(deviceId: string, kind: RemoteKind): boolean {
  const opened = window.open(sessionPath(deviceId, kind), "_blank");
  if (!opened) return false;
  opened.opener = null;
  return true;
}

/**
 * Opens `path` in the window named after `key`, or brings that window forward (pointing it at `path` if it shows
 * another page). One key, one window: a device's remote session uses the device ID, a Hyper-V console the session ID.
 * Returns false when the browser blocked the window.
 */
export function openPathWindow(key: string, path: string): boolean {
  const name = SESSION_WINDOW_PREFIX + key;
  const existing = windows.get(name);
  if (existing && !existing.closed) {
    if (existing.location.pathname + existing.location.search + existing.location.hash !== path) existing.location.assign(path);
    existing.focus();
    return true;
  }
  const { availWidth, availHeight, availLeft, availTop } = window.screen as Screen & { availLeft?: number; availTop?: number };
  const width = Math.max(800, Math.min(1440, availWidth - 64));
  const height = Math.max(600, Math.min(960, availHeight - 64));
  const left = (availLeft ?? 0) + Math.max(0, Math.round((availWidth - width) / 2));
  const top = (availTop ?? 0) + Math.max(0, Math.round((availHeight - height) / 2));
  const opened = window.open(path, name, `popup=yes,width=${width},height=${height},left=${left},top=${top}`);
  if (!opened) return false;
  windows.set(name, opened);
  opened.focus();
  return true;
}

/** A window made on a click and pointed at a session later, or given up. */
export interface HeldWindow {
  /** Shows the session; false when the browser blocked it. */
  open: () => boolean;
  release: () => void;
}

/**
 * Makes the device's session window now, saying `message`, for a session that waits on an answer. A session window
 * already open for the device is left as it is until then. Null when the browser blocked the window.
 */
export function holdSessionWindow(deviceId: string, message: string): HeldWindow | null {
  const name = SESSION_WINDOW_PREFIX + deviceId;
  const show = () => openSessionWindow(deviceId, "desktop");
  const existing = windows.get(name);
  if (existing && !existing.closed) return { open: show, release: () => {} };
  if (!openPathWindow(deviceId, "about:blank")) return null;
  const waiting = windows.get(name);
  if (!waiting) return null;
  waiting.document.title = "Waiting · EasyRMM";
  waiting.document.body.textContent = message;
  return {
    open: show,
    release: () => {
      waiting.close();
      windows.delete(name);
    },
  };
}
