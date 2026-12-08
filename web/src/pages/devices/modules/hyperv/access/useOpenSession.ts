import { useCallback, useEffect, useRef, useState } from "react";
import { api, ApiError } from "../../../../../api/client";
import type { Device } from "../../../../../api/types";
import { openPathWindow } from "../../../sessionWindow";
import { readModule } from "../../winmod";
import { refusalText } from "../refusals";
import type { VmRow } from "../types";
import { LIMITS, type SessionKind } from "./contract.gen";
import { viewerPath, type OpenSessionBody, type OpenSessionResult } from "./viewerLink";

/** The refusal for a guest address the server has no fresh facts to check: the dialog reads them again and retries once. */
const CONSOLE_INFO_NEEDED = "console_info_needed";

/** The address of the sessions of one VM on its host (the contract's `api.openPath`, relative to the API root). */
export const sessionsPath = (deviceId: string, vmId: string) => `/hyperv/hosts/${encodeURIComponent(deviceId)}/vms/${encodeURIComponent(vmId)}/sessions`;
export const hostSessionsPath = (deviceId: string) => `/hyperv/hosts/${encodeURIComponent(deviceId)}/sessions`;

/** The size the session asks for: about what the viewer's window will have, in whole multiples of 4. */
export function displaySize(): { width: number; height: number } {
  const w = Math.max(800, Math.min(1440, window.screen.availWidth - 64));
  const h = Math.max(600, Math.min(960, window.screen.availHeight - 64)) - 48;
  return { width: Math.floor(w / 4) * 4, height: Math.floor(h / 4) * 4 };
}

/** The one plain sentence for a failed open: the contract's sentence for its code, or what the server said. */
export function openFailure(e: unknown): string {
  if (e instanceof ApiError) {
    if (e.code === "step_up_required") return "Confirm with your second factor to open it, then try again.";
    if (e.status === 403 || e.status === 404) return "You are not allowed to open this, or the virtual machine is not on this host any more.";
    return refusalText({ code: e.code, message: e.message });
  }
  return "Opening it failed. Check that you are online and try again.";
}

export type OpenPhase =
  | { name: "form" }
  /** The request is out. The viewer's window shows the rest of the wait. */
  | { name: "opening" }
  /** Another person's console on this VM would be disconnected: the person decides before the window opens. */
  | { name: "confirm"; result: OpenSessionResult }
  /** The session exists but the browser would not open its window: one click opens it. */
  | { name: "blocked"; result: OpenSessionResult }
  | { name: "done" };

export interface SessionTarget {
  device: Device;
  vm: Pick<VmRow, "id" | "name">;
  kind: SessionKind;
  /** The account's name for the viewer's banner. Never a password. */
  account: string;
}

/**
 * What the console and guest remote desktop dialogs share: sending the open request, the warning when it would take over
 * another person's console, the viewer's window, and ending a session the person turned down. The ticket lives only in
 * this state and in the window's address fragment; it is used once.
 */
export function useOpenSession(target: SessionTarget, onDone: () => void) {
  const [phase, setPhase] = useState<OpenPhase>({ name: "form" });
  const [error, setError] = useState<string | null>(null);
  const targetRef = useRef(target);
  targetRef.current = target;
  const pending = useRef<OpenSessionResult | null>(null);

  const launch = useCallback((result: OpenSessionResult): boolean => {
    const t = targetRef.current;
    return openPathWindow(
      result.sessionId,
      viewerPath({
        sessionId: result.sessionId,
        streamPath: result.streamPath,
        ticket: result.ticket,
        kind: t.kind,
        deviceId: t.device.id,
        vmId: t.vm.id,
        vmName: t.vm.name,
        hostName: t.device.name,
        account: t.account || undefined,
        endsAt: result.endsAt,
      }),
    );
  }, []);

  const end = useCallback((result: OpenSessionResult) => {
    // Ending is the safe direction; a failure here leaves the session to its 45-second pending limit.
    void api.del(`${hostSessionsPath(targetRef.current.device.id)}/${result.sessionId}`).catch(() => undefined);
  }, []);

  const finish = useCallback(
    (result: OpenSessionResult) => {
      pending.current = null;
      if (launch(result)) {
        setPhase({ name: "done" });
        onDone();
      } else {
        pending.current = result;
        setPhase({ name: "blocked", result });
      }
    },
    [launch, onDone],
  );

  /**
   * Sends the request. `refused` sees the failure's code first: when it returns true the failure was handled by the caller (the
   * console's fall back to an account form) and no error is shown.
   */
  const open = useCallback(
    async (body: OpenSessionBody, refused?: (code: string) => boolean) => {
      setError(null);
      setPhase({ name: "opening" });
      try {
        const t = targetRef.current;
        let result: OpenSessionResult;
        try {
          result = await api.post<OpenSessionResult>(sessionsPath(t.device.id, t.vm.id), body);
        } catch (e) {
          // The server checks a guest address against the host's own latest facts and has none that are fresh: read them again, once.
          if (!(e instanceof ApiError && e.code === CONSOLE_INFO_NEEDED)) throw e;
          await readModule(t.device.id, "hyperv.console_info", { vmId: t.vm.id }, { maxAgeSeconds: 5 });
          result = await api.post<OpenSessionResult>(sessionsPath(t.device.id, t.vm.id), body);
        }
        if (result.takesOver.length > 0) {
          pending.current = result;
          setPhase({ name: "confirm", result });
        } else {
          finish(result);
        }
      } catch (e) {
        if (!(e instanceof ApiError && refused?.(e.code))) setError(openFailure(e));
        setPhase({ name: "form" });
      }
    },
    [finish],
  );

  /** The person agreed to take the console over, or asked for the blocked window again. */
  const proceed = useCallback((result: OpenSessionResult) => finish(result), [finish]);

  /** The person turned the warning down, or the ticket ran out: the waiting session ends and the form comes back. */
  const decline = useCallback(
    (why?: string) => {
      const result = pending.current;
      pending.current = null;
      if (result) end(result);
      if (why) setError(why);
      setPhase({ name: "form" });
    },
    [end],
  );

  /** For the dialog's own close: a session still waiting for its window ends with it. */
  const abandon = useCallback(() => {
    const result = pending.current;
    pending.current = null;
    if (result) end(result);
  }, [end]);

  return { phase, error, open, proceed, decline, abandon };
}

/**
 * Seconds left of a window of `seconds` that starts when the component using it first shows, counted down twice a second and
 * never below 0. A ticket's time is counted from here, not from the server's clock, which may differ from this computer's.
 */
export function useCountdown(seconds: number): number {
  const [start] = useState(() => Date.now());
  const [now, setNow] = useState(start);
  useEffect(() => {
    const t = window.setInterval(() => setNow(Date.now()), 500);
    return () => window.clearInterval(t);
  }, []);
  return Math.max(0, Math.ceil(seconds - (now - start) / 1000));
}

/** How long a person has to decide before the session's one-time ticket runs out, less what the open itself took. */
export const DECISION_SECONDS = LIMITS.ticketSeconds - 3;

/** The progress text of an open, which can take most of the contract's setup time on a slow host. */
export const OPENING_TEXT = `Connecting through the host… this can take up to 15 seconds`;
export const STILL_OPENING_TEXT = `Still connecting. A slow host can take up to ${LIMITS.setupSeconds} seconds.`;
