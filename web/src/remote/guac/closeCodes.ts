import { CLOSE_REASONS, NO_RECONNECT_REASONS } from "../../pages/devices/modules/hyperv/access/contract.gen";
import { ACCESS_REFUSALS } from "../../pages/devices/modules/hyperv/access/refusals";

export interface CloseInfo {
  code: number;
  /** Plain English: what happened. */
  message: string;
  /** Whether starting a new session could help; false when the person must sign in again or has lost the right. */
  canRetry: boolean;
  /** The contract's refusal code when the session ended because the host refused it (the close text of a 1008 close). */
  refusal?: string;
}

/** Codes after which a new session would only fail the same way: the contract's `noReconnectReasons` (the sign-in ended or the account was turned off). */
const NO_RETRY = new Set(CLOSE_REASONS.filter((r) => (NO_RECONNECT_REASONS as readonly string[]).includes(r.reason)).map((r) => r.ws));

/** The sentence for a WebSocket close code of the relay stream (contract section 2); anything else is a lost connection. */
export function closeInfo(code: number, startedOpen: boolean, reason = ""): CloseInfo {
  // The host's refusal reaches the viewer as a policy-violation close whose text is the refusal's code: say its sentence.
  if (code === 1008 && Object.hasOwn(ACCESS_REFUSALS, reason)) return { code, message: ACCESS_REFUSALS[reason]!, canRetry: true, refusal: reason };
  const known = CLOSE_REASONS.find((r) => r.ws === code);
  if (known) return { code, message: known.text, canRetry: !NO_RETRY.has(code) };
  // 1006 and the like: no close frame came. Before the first frame that is a refused or expired ticket or a server that
  // could not be reached; afterwards it is a dropped connection.
  return {
    code,
    message: startedOpen ? "The connection was lost." : "The session could not be reached. Its one-time link may have expired.",
    canRetry: true,
  };
}
