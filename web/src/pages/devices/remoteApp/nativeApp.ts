import { useCallback, useState } from "react";
import { api, ApiError, saveDownload } from "../../../api/client";
import type { Device } from "../../../api/types";
import { ACCESS_REFUSALS } from "../modules/hyperv/access/refusals";
import { CAPABILITY_RDP_RELAY } from "../modules/hyperv/access/native.gen";

/**
 * Opening a remote desktop in the operator's own Remote Desktop app (ADR-0107): the server answers a `.rdp` file whose one-time
 * token the app presents to EasyRMM's gateway, and the agent relays to the computer. The words below are the plan's.
 */

/** The label of the choice, the same on a device and on a virtual machine. */
export const NATIVE_LABEL = "Open in Remote Desktop app";
export const BROWSER_LABEL = "Open in the browser";

/** What the app asks for, in one plain line, per target. */
export const NATIVE_ASKS = {
  device: "The app asks for the computer's Windows sign-in. Saved credentials work only in the browser.",
  guest: "The app asks for the Windows sign-in of the virtual machine.",
  console: "The app asks for no Windows sign-in: the account is in the file, and its one-time password is shown here once.",
  hostAccount: "The app asks for an account of the Hyper-V host.",
} as const;

export const RECONNECT_NOTE = "If the connection drops, the app can reconnect with the same file for a few minutes.";
export const CERTIFICATE_NOTE = "Your computer must trust this server's certificate. A public name with Let's Encrypt avoids this.";
export const REMEMBER_NOTE = 'Do not tick "Remember me" in the app.';
export const CLIPBOARD_NOTE = "Copy puts the password in Windows clipboard history, and in cloud clipboard sync where that is on.";
export const PASSWORD_REACH_NOTE = "The account opens this one virtual machine's console. It can also make network logons to the host until the session ends.";

/** The answer to a download (the server's `relay.NativeResult`). The password is there only for a console with a temporary account. */
export interface NativeResult {
  sessionId: string;
  rdpFile: string;
  fileName: string;
  label: string;
  expiresAt: string;
  endsAt: string;
  account?: string;
  password?: string;
}

/** What is kept of an answer after the file is saved: the file itself holds the one-time token, so it is dropped. */
export interface NativeShown {
  sessionId: string;
  fileName: string;
  label: string;
  /** Seconds the file can be used, counted from when it arrived (the server's clock may differ from this computer's). */
  validSeconds: number;
  endsAt: string;
  account?: string;
  password?: string;
}

/** The one plain sentence for a failed download: the contract's sentence for its code, or a word on a step-up or rights. */
export function nativeFailure(e: unknown): string {
  if (e instanceof ApiError) {
    if (e.code === "step_up_required") return "Confirm with your second factor to download the file, then try again.";
    if (e.code === "rate_limited" || e.status === 429) return "Too many files were downloaded in a minute. Wait a moment and try again.";
    const known = ACCESS_REFUSALS[e.code];
    if (known) return known;
    if (e.status === 403 || e.status === 404) return "You are not allowed to open this, or it is no longer there.";
    return e.message;
  }
  return "The download failed. Check that you are online and try again.";
}

/** Why the Remote Desktop app cannot open this device from the device's own facts, or null; the gateway's own reason comes from the server. */
export function nativeDeviceReason(d: Pick<Device, "agent" | "online">): string | null {
  if (!d.agent) return "The EasyRMM agent is not installed on this device.";
  if (!d.online) return "The device is offline.";
  if (!d.agent.accepts?.includes(CAPABILITY_RDP_RELAY)) return ACCESS_REFUSALS.agent_too_old ?? "The agent is too old for this.";
  return null;
}

/**
 * The file's bytes. The server sends the file as base64 because it is UTF-16LE with a byte order mark, which no JSON string
 * holds; saving the text as it arrived would write a file that Remote Desktop cannot read.
 */
export function rdpFileBytes(rdpFile: string): Uint8Array<ArrayBuffer> {
  const bin = atob(rdpFile);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return bytes;
}

function saveFile(r: NativeResult): void {
  saveDownload({ blob: new Blob([rdpFileBytes(r.rdpFile)], { type: "application/x-rdp" }), filename: r.fileName });
}

/** The time of day an end time shows as ("14:32"). */
export function clockTime(iso: string): string {
  const d = new Date(iso);
  return Number.isNaN(d.getTime()) ? "" : d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
}

/** "2 minutes", or "45 seconds" under a minute and a half. */
export function withinText(seconds: number): string {
  if (seconds < 90) return `${Math.max(1, Math.round(seconds))} seconds`;
  return `${Math.round(seconds / 60)} minutes`;
}

export type NativePhase = { name: "idle" } | { name: "busy" } | { name: "done"; shown: NativeShown };

/**
 * Sends the download request to `path` and saves the file the answer holds. The answer goes into no query cache and no log:
 * only this state keeps what is shown (the one-time password included), and it is gone when the dialog closes or `clear` runs.
 * The step-up is asked for by the API client; a refusal to confirm arrives here as `step_up_required`.
 */
export function useNativeDownload(path: string, onFinished?: () => void) {
  const [phase, setPhase] = useState<NativePhase>({ name: "idle" });
  const [error, setError] = useState<string | null>(null);

  const start = useCallback(
    async (body: Record<string, unknown>, refused?: (code: string) => boolean) => {
      setError(null);
      setPhase({ name: "busy" });
      try {
        const r = await api.post<NativeResult>(path, body);
        saveFile(r);
        const left = (new Date(r.expiresAt).getTime() - Date.now()) / 1000;
        setPhase({
          name: "done",
          shown: {
            sessionId: r.sessionId,
            fileName: r.fileName,
            label: r.label,
            validSeconds: Number.isFinite(left) ? Math.min(600, Math.max(30, left)) : 120,
            endsAt: r.endsAt,
            account: r.account,
            password: r.password,
          },
        });
        onFinished?.();
      } catch (e) {
        setPhase({ name: "idle" });
        if (!(e instanceof ApiError && refused?.(e.code))) setError(nativeFailure(e));
      }
    },
    [path, onFinished],
  );

  const clear = useCallback(() => setPhase({ name: "idle" }), []);
  return { phase, error, start, clear };
}
