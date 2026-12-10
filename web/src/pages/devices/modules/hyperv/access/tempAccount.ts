/**
 * The console's one-click sign-in (ADR-0104, amendment): the host's agent makes an account for the one session and removes it
 * when the session ends. When the host cannot (a domain controller, a policy that stops local accounts signing in over the
 * network, a Hyper-V module without the cmdlets, an agent that is too old, or a refusal when it tried), the session's window
 * asks for one user name and password and says why in one sentence.
 */

/** A refusal code that means "no temporary account here": the window then asks for an account and says why. */
export function isTempFallback(code: string): boolean {
  return code === "agent_too_old" || code.startsWith("account_");
}

const KEY = "easyrmm.hyperv.console.no-temporary-account.";
const REMEMBER_MS = 24 * 60 * 60 * 1000;

/**
 * What the last console of a host said about temporary accounts, kept in this browser so the window asks for the account
 * next time without a failed try. Only a refusal code is kept, never an account or a password.
 */
export function readNoTemp(deviceId: string): string | null {
  try {
    const [code, at] = (window.localStorage.getItem(KEY + deviceId) ?? "").split("@");
    // A refusal is kept for a day: a host's policy may change, and the next try then finds out.
    return code && isTempFallback(code) && Date.now() - Number(at) < REMEMBER_MS ? code : null;
  } catch {
    return null;
  }
}

export function writeNoTemp(deviceId: string, code: string): void {
  try {
    window.localStorage.setItem(KEY + deviceId, `${code}@${Date.now()}`);
  } catch {
    // Without storage the next console simply tries again.
  }
}
