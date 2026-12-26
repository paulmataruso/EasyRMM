import { useCallback, useEffect, useRef, useState } from "react";
import { api, ApiError } from "../../../../../api/client";
import type { RdpCredential, RdpCredentialInput } from "../../../../../api/types";
import { rdpCredentialsPath } from "../../../RdpCredentials";
import { readModule } from "../../winmod";
import { ACCESS_REFUSALS } from "./refusals";
import { GUEST_RDP_DEFAULT_PORT, type ConsoleInfoResult, type SessionKind } from "./contract.gen";
import { isTempFallback, readNoTemp, writeNoTemp } from "./tempAccount";
import { openFailure, sessionsPath } from "./useOpenSession";
import type { OpenSessionBody, OpenSessionResult } from "./viewerLink";

/** What the host said when the open asked for no account: none applies, so the window asks for one. */
export const CREDENTIAL_NEEDED = "credential_needed";

/** The sentences for the account prompt, by what it is for. */
export const PROMPT_TEXT = {
  console: "Enter an account of the Hyper-V host, one in its Hyper-V Administrators group. It is not an account inside the virtual machine.",
  guest_rdp: "Enter an account of the virtual machine.",
} as const;

/** The one sentence for why no address is offered: the host has no path to the VM's switch, or has not seen the VM on it. */
export function noAddressText(path: string | undefined): string {
  return path === "no_host_path" ? ACCESS_REFUSALS.no_host_path! : ACCESS_REFUSALS.address_unknown!;
}

/** A typed account, held only until the request is sent. */
export interface TypedAccount {
  domain: string;
  username: string;
  password: string;
  /** Keep it as a saved credential of the computer it belongs to, so the next time is one click. */
  save: boolean;
}

export type LaunchState =
  | { name: "idle" }
  /** The request is out. */
  | { name: "opening" }
  /** No saved account applies (or the host would not make a temporary one): the window asks for one user name and password. */
  | { name: "prompt"; notice?: string }
  /** Another person's console on this VM would be disconnected: the person decides first. */
  | { name: "takeover"; result: OpenSessionResult }
  | { name: "failed"; message: string }
  | { name: "ready"; result: OpenSessionResult };

export interface LaunchTarget {
  kind: SessionKind | null;
  /** The Hyper-V host. */
  device: string;
  vmId: string;
  /** The computer a typed account is saved for: the host for a console, the linked computer for a guest session; null when there is none. */
  saveDeviceId: string | null;
}

/** The size the window's screen has now, in whole multiples of 4, under the viewer's 48 px header. */
export function viewSize(): { width: number; height: number } {
  const w = Math.max(320, Math.min(8192, window.innerWidth));
  const h = Math.max(320, Math.min(8192, window.innerHeight - 48));
  return { width: Math.floor(w / 4) * 4, height: Math.floor(h / 4) * 4 };
}

/** The refusals that mean the account itself was not accepted: the window asks for another instead of ending. */
function asksForAccount(code: string): boolean {
  return code === CREDENTIAL_NEEDED || code === "host_auth_failed" || isTempFallback(code);
}

async function saveTyped(t: TypedAccount, deviceId: string, forConsole: boolean): Promise<{ savedId: string }> {
  const input: RdpCredentialInput = { label: "", domain: t.domain.trim(), username: t.username.trim(), password: t.password };
  const saved = await api.put<RdpCredential>(rdpCredentialsPath(deviceId), input);
  if (forConsole) await api.put(`${rdpCredentialsPath(deviceId)}/${saved.id}/vm-console`, { allowed: true });
  return { savedId: saved.id };
}

/**
 * The open of a one-click session, made from the session's own window (ADR-0104, one-click): the server chooses the account
 * (the saved one that applies, else a console's temporary one), and only when none applies does the window ask for a user
 * name and password; where there are accounts to choose between, the window asks which first (ADR-0126) and passes it to
 * `run`. The ticket never leaves this state. `start` runs by itself once when `enabled`.
 */
export function useLaunch(target: LaunchTarget, enabled: boolean) {
  const [state, setState] = useState<LaunchState>({ name: "idle" });
  const ref = useRef(target);
  ref.current = target;
  const pending = useRef<OpenSessionResult | null>(null);

  const post = useCallback(async (body: OpenSessionBody): Promise<OpenSessionResult> => {
    const t = ref.current;
    try {
      return await api.post<OpenSessionResult>(sessionsPath(t.device, t.vmId), body);
    } catch (e) {
      // The server checks a guest address against the host's own latest facts and has none that are fresh: read them again, once.
      if (!(e instanceof ApiError && e.code === "console_info_needed")) throw e;
      await readModule(t.device, "hyperv.console_info", { vmId: t.vmId }, { maxAgeSeconds: 5 });
      return await api.post<OpenSessionResult>(sessionsPath(t.device, t.vmId), body);
    }
  }, []);

  /** The saved account the person chose, kept for the next open of this window (Try again, the basic session fallback). */
  const savedId = useRef<string | null>(null);

  /** Opens with the saved account chosen (`opts.savedId`, or the last one chosen here), a typed one, or the server's own choice. */
  const run = useCallback(
    async (typed?: TypedAccount, opts?: { basic?: boolean; savedId?: string }) => {
      const t = ref.current;
      if (!t.kind) return;
      if (typed) savedId.current = null;
      else if (opts?.savedId) savedId.current = opts.savedId;
      setState({ name: "opening" });
      try {
        const body: OpenSessionBody = { kind: t.kind, credential: {}, size: viewSize(), dpi: 96 };
        if (opts?.basic) body.basic = true;
        if (t.kind === "console" && !opts?.basic) {
          // The server picks the enhanced session from the host's own latest facts, so they are freshened just before it opens. A
          // stored read of two minutes or less is reused: that is the same window the server trusts for the enhanced decision
          // (hyperv/relay enhancedFactsMaxAge), so a recent read means no fresh host read here for a choice it would only remake.
          // A host that cannot be read now opens the basic session.
          await readModule<ConsoleInfoResult>(t.device, "hyperv.console_info", { vmId: t.vmId }, { maxAgeSeconds: 120 }).catch(() => undefined);
        }
        if (t.kind === "guest_rdp") {
          // The first address the host can prove, the VM's own report first: nothing to pick, no port to type.
          const info = await readModule<ConsoleInfoResult>(t.device, "hyperv.console_info", { vmId: t.vmId }, { maxAgeSeconds: 30 });
          const data = info.data;
          const address = data?.guestSuggested?.[0] ?? data?.guestAddresses?.[0];
          if (!address) {
            setState({ name: "failed", message: info.offline ? "The host is offline, so it cannot say which addresses this virtual machine has." : noAddressText(data?.guestPath) });
            return;
          }
          body.address = address;
          body.port = GUEST_RDP_DEFAULT_PORT;
        }
        if (typed) {
          if (typed.save && t.saveDeviceId) {
            body.credential = await saveTyped(typed, t.saveDeviceId, t.kind === "console");
            savedId.current = body.credential.savedId ?? null;
          } else body.credential = { ...(typed.domain.trim() ? { domain: typed.domain.trim() } : {}), username: typed.username.trim(), password: typed.password };
        } else if (savedId.current) {
          body.credential = { savedId: savedId.current };
        } else {
          body.credential = { auto: true, ...(t.kind === "console" && readNoTemp(t.device) ? { noTemporary: true } : {}) };
        }
        const result = await post(body);
        if (result.takesOver.length > 0) {
          pending.current = result;
          setState({ name: "takeover", result });
        } else {
          setState({ name: "ready", result });
        }
      } catch (e) {
        if (e instanceof ApiError && asksForAccount(e.code)) {
          if (isTempFallback(e.code) && e.code !== "agent_too_old") writeNoTemp(t.device, e.code);
          setState({ name: "prompt", notice: e.code === CREDENTIAL_NEEDED ? undefined : (ACCESS_REFUSALS[e.code] ?? e.message) });
          return;
        }
        setState({ name: "failed", message: openFailure(e) });
      }
    },
    [post],
  );

  const started = useRef(false);
  useEffect(() => {
    if (!enabled || started.current) return;
    started.current = true;
    void run();
  }, [enabled, run]);

  /** Back to before the open, to choose the account again. */
  const reset = useCallback(() => {
    savedId.current = null;
    setState({ name: "idle" });
  }, []);

  /** A saved account was chosen for this window, so an open again signs in with it. */
  const chosen = useCallback(() => savedId.current !== null, []);

  /** The session ended because the host would not make or accept the account: ask for one. */
  const ask = useCallback((notice?: string) => setState({ name: "prompt", notice }), []);

  /** The person agreed to take the console over. */
  const proceed = useCallback(() => {
    const r = pending.current;
    pending.current = null;
    if (r) setState({ name: "ready", result: r });
  }, []);

  /** The person turned the warning down, or the ticket ran out: the waiting session ends. */
  const decline = useCallback((message: string) => {
    const r = pending.current;
    pending.current = null;
    if (r) void api.del(`/hyperv/hosts/${encodeURIComponent(ref.current.device)}/sessions/${r.sessionId}`).catch(() => undefined);
    setState({ name: "failed", message });
  }, []);

  return { state, run, ask, reset, chosen, proceed, decline };
}
