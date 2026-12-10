import { useEffect, useState } from "react";
import { ApiError } from "../../../../../api/client";
import { refusalText } from "../refusals";
import { LIMITS } from "./contract.gen";

/** The address of the sessions of one VM on its host (the contract's `api.openPath`, relative to the API root). */
export const sessionsPath = (deviceId: string, vmId: string) => `/hyperv/hosts/${encodeURIComponent(deviceId)}/vms/${encodeURIComponent(vmId)}/sessions`;
export const hostSessionsPath = (deviceId: string) => `/hyperv/hosts/${encodeURIComponent(deviceId)}/sessions`;

/** The one plain sentence for a failed open: the contract's sentence for its code, or what the server said. */
export function openFailure(e: unknown): string {
  if (e instanceof ApiError) {
    if (e.code === "step_up_required") return "Confirm with your second factor to open it, then try again.";
    if (e.status === 403 || e.status === 404) return "You are not allowed to open this, or the virtual machine is not on this host any more.";
    return refusalText({ code: e.code, message: e.message });
  }
  return "Opening it failed. Check that you are online and try again.";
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
