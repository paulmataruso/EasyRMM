/**
 * The GPO editor can open in a browser window of its own, like a remote session. Each GPO of each device gets one window, named after both, so
 * asking again brings that window forward instead of stacking up windows.
 */
const GPO_WINDOW_PREFIX = "easyrmm-gpo-";

const windows = new Map<string, Window>();

export function gpoEditPath(deviceId: string, gpoId: string): string {
  return `/devices/${encodeURIComponent(deviceId)}/gpo/${encodeURIComponent(gpoId)}/edit`;
}

/** Opens a GPO's editor in its own window, or brings its open window forward. Returns false when the browser blocked the window. */
export function openGpoWindow(deviceId: string, gpoId: string): boolean {
  const path = gpoEditPath(deviceId, gpoId);
  const name = `${GPO_WINDOW_PREFIX}${deviceId}-${gpoId}`;
  const existing = windows.get(name);
  if (existing && !existing.closed) {
    existing.focus();
    return true;
  }
  const { availWidth, availHeight, availLeft, availTop } = window.screen as Screen & { availLeft?: number; availTop?: number };
  const width = Math.max(900, Math.min(1500, availWidth - 96));
  const height = Math.max(640, Math.min(980, availHeight - 96));
  const left = (availLeft ?? 0) + Math.max(0, Math.round((availWidth - width) / 2));
  const top = (availTop ?? 0) + Math.max(0, Math.round((availHeight - height) / 2));
  const opened = window.open(path, name, `popup=yes,width=${width},height=${height},left=${left},top=${top}`);
  if (!opened) return false;
  windows.set(name, opened);
  opened.focus();
  return true;
}
