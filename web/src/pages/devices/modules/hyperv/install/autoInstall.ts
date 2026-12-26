import { ApiError } from "../../../../../api/client";
import { refusalText } from "../refusals";
import { check, encodeKey, probe, sshProbe, startInstall, type Account, type Install, type LinuxAccess, type Outcome, type Preflight, type Probe, type SshProbe } from "./api";

// "Install EasyRMM agent" as one action (ADR-0104 as simplified 2026-12-10). The dialog opens and this runs: the host reads the machine (which
// system it is), the host's agent tries the server's addresses from inside the machine until one is reachable, and the install starts from that
// green check. The account is the saved one that applies, and the person is asked only for what no saved value gives: an account when none
// is saved, the system when the machine does not say, and, for Linux, the SSH key to trust the first time.

export type Os = "windows" | "linux";

/** What the person has typed so far. Everything is optional: the first run asks for nothing. */
export interface Inputs {
  os?: Os;
  user?: string;
  password?: string;
  /** Windows: sign in with the stored Active Directory account. */
  useAd?: boolean;
  /** Linux: the machine's address and port when the host could prove none, a key to log in with, and the sudo password. */
  sshAddress?: string;
  sshPort?: string;
  privateKey?: string;
  passphrase?: string;
  sudo?: string;
  /** Linux: the SSH key fingerprint the person confirmed. */
  trustedKey?: string;
}

/** What the run still needs from the person. Only what is true is set. */
export interface Need {
  /** The system is Linux (said by the machine or the person): the account then has SSH's extra fields. */
  linux?: boolean;
  os?: boolean;
  /** The host proved no address of the machine: ask for it. */
  address?: boolean;
  /** The key the machine showed, to be confirmed once. */
  hostKey?: SshProbe;
  account?: boolean;
}

/** Why a run stopped: the step, the addresses that were tried, the refusal code and the message to show. */
export interface Failure {
  step: string;
  addresses: string[];
  code: string;
  message: string;
  /** The address the failing check looked at, as the machine reported it (a server's name and port), when it said one. */
  address?: string;
}

export type Stop = { kind: "need"; need: Need } | { kind: "failed"; failure: Failure } | { kind: "started"; install: Install };

/** The steps of the run before the install itself, for the list the dialog shows. */
export const PHASES = ["Reading the machine", "Checking the way to the server", "Starting the installer"] as const;
export type Phase = 0 | 1 | 2;

/** What each step of a check says, in the words a person reads. A step the table does not know is its name, spaced. */
const STEP_WORDS: Record<string, string> = {
  connecting: "Signing in to the machine",
  checking_route: "Reaching the EasyRMM server",
  checking_dns: "Looking up the EasyRMM server's name",
  checking_tls: "Trusting the EasyRMM server's certificate",
  checking_agent: "Looking for an agent already in the machine",
  checking_other_dns: "Reaching the other servers the agents use",
  checking_other_route: "Reaching the other servers the agents use",
  probing: "Reading the machine",
  reading_ssh_key: "Reading the machine's SSH key",
  starting: "Starting the installer",
};

export function stepText(step: string): string {
  return STEP_WORDS[step] ?? (step === "" ? "The check" : step.replace(/_/g, " ").replace(/^./, (c) => c.toUpperCase()));
}

/** What the words of a code say here: the console's table, or the message the server sent. */
export function codeText(code: string, message = ""): string {
  return refusalText({ code, message });
}

/** The codes that say this address does not work from the machine, so the next address may. The others (a wrong account, a stopped VM) hold for all. */
const ADDRESS_CODES = new Set(["guest_no_route", "guest_no_dns", "guest_tls_refused", "guest_proxy_required"]);

const hasAccount = (i: Inputs) => (i.user ?? "").trim() !== "" || (i.password ?? "") !== "" || (i.privateKey ?? "").trim() !== "";

function accountOf(i: Inputs): Account {
  if (i.useAd) return { useAdAccount: true };
  return hasAccount(i) ? { guestUser: (i.user ?? "").trim(), guestPassword: i.password ?? "" } : {};
}

/** The request fields of a Linux machine: the key goes as base64 of its text, since a request value holds no line break. */
export function linuxFields(i: Inputs, address: string, port: number, hostKey: string): LinuxAccess {
  return {
    os: "linux",
    sshAddress: address,
    ...(port !== 22 ? { sshPort: port } : {}),
    sshHostKey: hostKey,
    ...((i.privateKey ?? "").trim() !== "" ? { sshPrivateKey: encodeKey(i.privateKey ?? "") } : {}),
    ...((i.passphrase ?? "") !== "" && (i.privateKey ?? "").trim() !== "" ? { sshKeyPassphrase: i.passphrase } : {}),
    ...((i.sudo ?? "") !== "" ? { sudoPassword: i.sudo } : {}),
  };
}

/** What a run learned that later runs reuse: the machine's own report and the keys it showed. A password is never kept here. */
export interface Cache {
  probe?: Outcome<Probe>;
  keys: Record<string, Outcome<SshProbe>>;
}

export interface Run {
  hostId: string;
  vmId: string;
  /** The server's addresses, the default first. */
  addresses: string[];
  inputs: Inputs;
  cache: Cache;
  signal: AbortSignal;
  onPhase: (p: Phase) => void;
}

const fail = (step: string, addresses: string[], code: string, message: string, extra: Partial<Failure> = {}): Stop => ({ kind: "failed", failure: { step, addresses, code, message, ...extra } });

function errorStop(e: unknown, step: string, addresses: string[]): Stop | "account_needed" {
  if (e instanceof ApiError) {
    if (e.code === "account_needed") return "account_needed";
    if (e.code === "step_up_required") return fail(step, addresses, e.code, "Confirm with your second factor, then try again.");
    if (e.status === 403 || e.status === 404) return fail(step, addresses, e.code, "You are not allowed to install an agent in this virtual machine, or it is not on this host any more.");
    return fail(step, addresses, e.code, codeText(e.code, e.message));
  }
  if (e instanceof DOMException && e.name === "AbortError") throw e;
  return fail(step, addresses, "network", "That did not work. Check that you are online and try again.");
}

function outcomeStop(o: Outcome<unknown>, step: string, addresses: string[]): Stop {
  if (o.failure) return fail(step, addresses, o.failure.code, codeText(o.failure.code, o.failure.message));
  return fail(step, addresses, "host_silent", o.lost ?? "The host did not answer.");
}

/** Runs the install as far as it can without the person: asks for what is missing, stops at a failure with its step and addresses, or starts the install. */
export async function runInstall(r: Run): Promise<Stop> {
  const { inputs, cache } = r;
  r.onPhase(0);
  if (!cache.probe) {
    try {
      cache.probe = await probe(r.hostId, r.vmId, r.signal);
    } catch (e) {
      const s = errorStop(e, "probing", []);
      return s === "account_needed" ? fail("probing", [], "account_needed", codeText("account_needed")) : s;
    }
  }
  const hint = cache.probe.data;
  // The machine's own report is a hint: it picks the system when it is plain, and the person is asked when it is not.
  const os: Os | null = inputs.os ?? (hint?.osHint === "linux" ? "linux" : hint?.osHint === "windows" ? "windows" : null);
  if (!os) return { kind: "need", need: { os: true } };

  let extra: Partial<LinuxAccess> = {};
  if (os === "linux") {
    const address = (inputs.sshAddress ?? "").trim() || hint?.verifiedAddresses?.[0] || "";
    if (!address) return { kind: "need", need: { address: true, linux: true } };
    const port = Number.parseInt(inputs.sshPort ?? "22", 10);
    const p = Number.isFinite(port) && port > 0 ? port : 22;
    const key = `${address}:${p}`;
    if (!cache.keys[key]) {
      try {
        cache.keys[key] = await sshProbe(r.hostId, r.vmId, address, p, r.signal);
      } catch (e) {
        const s = errorStop(e, "reading_ssh_key", []);
        return s === "account_needed" ? fail("reading_ssh_key", [], "account_needed", codeText("account_needed")) : s;
      }
    }
    const read = cache.keys[key]!;
    if (!read.data) {
      delete cache.keys[key];
      return outcomeStop(read, "reading_ssh_key", []);
    }
    // The key came over the network, so it proves nothing until a person compared it: once per machine.
    if (inputs.trustedKey !== read.data.hostKey) return { kind: "need", need: { hostKey: read.data, linux: true } };
    extra = linuxFields(inputs, address, p, read.data.hostKey);
  }

  // The first address of the server that the machine can reach is the one to install from.
  r.onPhase(1);
  const tried: string[] = [];
  let green: { runId: string; url: string } | null = null;
  let last: Stop | null = null;
  for (const url of r.addresses) {
    tried.push(url);
    let res: { runId: string; outcome: Outcome<Preflight> };
    try {
      res = await check(r.hostId, r.vmId, url, { ...accountOf(inputs), ...extra }, r.signal);
    } catch (e) {
      const s = errorStop(e, "connecting", tried);
      if (s === "account_needed") return { kind: "need", need: { account: true, linux: os === "linux" } };
      return s;
    }
    const d = res.outcome.data;
    if (d?.ok) {
      green = { runId: res.runId, url };
      break;
    }
    if (d) {
      // The address the check failed on can be another server's (EasyPatch's, MeshCentral's): the failure says which.
      last = fail(d.step ?? "", [...tried], d.code ?? "", codeText(d.code ?? "", "The machine is not ready."), { address: d.address });
      if (!ADDRESS_CODES.has(d.code ?? "")) return last;
      continue;
    }
    return outcomeStop(res.outcome, "connecting", tried);
  }
  if (!green) return last ?? fail("checking_route", tried, "guest_no_route", codeText("guest_no_route"));

  r.onPhase(2);
  try {
    const i = await startInstall(r.hostId, r.vmId, { checkRunId: green.runId, serverUrl: green.url, ...accountOf(inputs), ...extra });
    return { kind: "started", install: i };
  } catch (e) {
    const s = errorStop(e, "starting", [green.url]);
    if (s === "account_needed") return { kind: "need", need: { account: true, linux: os === "linux" } };
    return s;
  }
}
