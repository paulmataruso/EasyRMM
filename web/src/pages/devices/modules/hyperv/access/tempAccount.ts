/**
 * The console's one-click sign-in (ADR-0104, amendment): the host's agent makes an account for the one session and removes it
 * when the session ends. When the host cannot (a domain controller, a policy that stops local accounts signing in over the
 * network, a Hyper-V module without the cmdlets, an agent that is too old, or a refusal when it tried), the console dialog asks
 * for an account as before and says why in one sentence.
 */

/** The text of the one-click choice. */
export const TEMP_NOTE = "EasyRMM makes a temporary account on the host for this session only and removes it when the console closes. You type nothing.";

/** A refusal code that means "no temporary account here": the dialog then shows the account form with the reason. */
export function isTempFallback(code: string): boolean {
  return code === "agent_too_old" || code.startsWith("account_");
}

const KEY = "easyrmm.hyperv.console.no-temporary-account.";

/**
 * What the last console of a host said about temporary accounts, kept in this browser so the dialog opens on the account form
 * next time without a failed try. Only a refusal code is kept, never an account or a password. A person can try again from the
 * dialog, which forgets it.
 */
export function readNoTemp(deviceId: string): string | null {
  try {
    const v = window.localStorage.getItem(KEY + deviceId);
    return v && isTempFallback(v) ? v : null;
  } catch {
    return null;
  }
}

export function writeNoTemp(deviceId: string, code: string): void {
  try {
    window.localStorage.setItem(KEY + deviceId, code);
  } catch {
    // Without storage the dialog simply asks again next time.
  }
}

export function clearNoTemp(deviceId: string): void {
  try {
    window.localStorage.removeItem(KEY + deviceId);
  } catch {
    // Nothing to forget.
  }
}
