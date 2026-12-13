// An enrolled device's EasyRMM agent, as far as the suite needs one: it signs its requests the way the real agent does
// (internal/agentproto: Ed25519 over the method, target, time, a nonce and the body's SHA-256), so the server cannot tell
// it apart, asks for work, starts it and reports its result, and reports its inventory and its disks' health.

import { createHash, generateKeyPairSync, randomBytes, sign, type KeyObject } from "node:crypto";
import { readFileSync } from "node:fs";
import type { APIRequestContext } from "@playwright/test";

// The time-state read the server's NTP sweep starts on its own, once, on every online Windows computer (ntpfleet,
// WindowsReadAge). It comes at the sweep's 10-minute tick, whatever a test is waiting for, so the stand-in drops it.
const NTP_SWEEP_READ = readFileSync(new URL("../../server/internal/winmod/ntp/scripts/status.ps1", import.meta.url), "utf8");

/** A device's key pair, and the public half as enrollment sends it: the raw Ed25519 key, base64. */
export function deviceKey(): { privateKey: KeyObject; publicKey: string } {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  return { privateKey, publicKey: publicKey.export({ format: "der", type: "spki" }).subarray(-32).toString("base64") };
}

/** What the server asks a device to run (agentproto.JobPayload). */
export interface JobPayload {
  runId: string;
  jobId: string;
  deviceId: string;
  shell: string;
  /** A PowerShell 7 script that may run in Windows PowerShell 5.1 (ADR-0064). */
  pwshFallback?: boolean;
  script: string;
  args: string[];
  timeoutSeconds: number;
  /** The parameters a script reads on standard input (ADR-0073); a sealed secret is in them from delivery. */
  params?: Record<string, unknown>;
  /** A structured job (ADR-0067, F2): the builtin it runs, its lane, and its input, base64 of the JSON bytes. */
  executor?: string;
  builtin?: string;
  lane?: string;
  input?: string;
}

/** What a structured job's input says (agentproto.RegistryInput). */
export interface RegistryInput {
  v: number;
  op: string;
  hive: string;
  view: string;
  path: string[];
  valueName?: string;
  term?: string;
  depth?: number;
  maxMatches?: number;
}

/** The capabilities of an agent that has F2 and the registry builtin (agentproto.CapJobStructured, CapBuiltin). */
export const REGISTRY_ACCEPTS = ["job.pwsh", "job.params", "job.structured", "builtin.registry.v1"];

/** The capabilities of an agent that has F2 and the event viewer's builtin (agentproto.CapBuiltin("eventlog", 1)). */
export const EVENTLOG_ACCEPTS = ["job.pwsh", "job.params", "job.structured", "builtin.eventlog.v1"];

/** The input of a structured job, decoded. */
export function inputOf(job: JobPayload): RegistryInput {
  return JSON.parse(Buffer.from(job.input ?? "", "base64").toString("utf8")) as RegistryInput;
}

/** The program a run started, as the agent reports it with the result (agentproto.Interpreter). */
export interface Interpreter {
  edition?: "Desktop" | "Core";
  version?: string;
  arch?: "x64" | "arm64" | "x86";
  path: string;
  fallback?: boolean;
}

/** A PowerShell the agent found, as its inventory lists it (agentproto.PowerShellInstall). */
export interface PowerShellInstall extends Interpreter {
  edition: "Desktop" | "Core";
  version: string;
  usable: boolean;
  reason?: string;
}

export class Agent {
  constructor(
    private readonly request: APIRequestContext,
    readonly deviceId: string,
    private readonly key: KeyObject,
  ) {}

  private async post(target: string, body: unknown) {
    const raw = Buffer.from(JSON.stringify(body));
    const ts = Math.floor(Date.now() / 1000);
    const nonce = randomBytes(18).toString("base64url");
    const message = ["EASYRMM-AGENT-SIG-V1", "POST", target, String(ts), nonce, createHash("sha256").update(raw).digest("hex")].join("\n");
    const sig = sign(null, Buffer.from(message), this.key).toString("base64url");
    const response = await this.request.post(target, {
      data: raw,
      headers: { "Content-Type": "application/json", Authorization: `EasyRMM-Agent device=${this.deviceId}, ts=${ts}, nonce=${nonce}, sig=${sig}` },
    });
    if (!response.ok()) throw new Error(`POST ${target}: ${response.status()} ${await response.text()}`);
    return response;
  }

  /**
   * A signed request of any method with a raw body, for the calls that are not JSON (a capture's gzip chunks) or that
   * read (a capture's status). The answer is returned whatever its status.
   */
  async signed(method: "GET" | "POST", target: string, body?: Buffer) {
    const raw = body ?? Buffer.alloc(0);
    const ts = Math.floor(Date.now() / 1000);
    const nonce = randomBytes(18).toString("base64url");
    const message = ["EASYRMM-AGENT-SIG-V1", method, target, String(ts), nonce, createHash("sha256").update(raw).digest("hex")].join("\n");
    const sig = sign(null, Buffer.from(message), this.key).toString("base64url");
    const headers = { "Content-Type": "application/json", Authorization: `EasyRMM-Agent device=${this.deviceId}, ts=${ts}, nonce=${nonce}, sig=${sig}` };
    return method === "GET" ? this.request.get(target, { headers }) : this.request.post(target, { data: raw, headers });
  }

  /**
   * The jobs waiting for the device. The server holds the poll open for a while when there are none. accepts lists the
   * job capabilities this agent's build takes ("job.pwsh"); without it the device's last list stands (ADR-0064).
   */
  async poll(accepts?: string[]): Promise<JobPayload[]> {
    const { jobs } = (await (await this.post("/api/agent/v1/jobs/poll", accepts ? { accepts } : {})).json()) as { jobs: { payload: string }[] };
    return jobs
      .map((j) => JSON.parse(Buffer.from(j.payload, "base64").toString("utf8")) as JobPayload)
      .filter((j) => j.script !== NTP_SWEEP_READ);
  }

  /** Whether the server lets the run start now. */
  async start(runId: string): Promise<boolean> {
    return ((await (await this.post(`/api/agent/v1/jobs/${runId}/start`, {})).json()) as { proceed: boolean }).proceed;
  }

  /** Sends the device's inventory (agentproto.Inventory), as the agent does at start and when it changes. */
  async inventory(inventory: unknown): Promise<void> {
    await this.post("/api/agent/v1/inventory", inventory);
  }

  /**
   * Sends a hardware report (agentproto.HardwareReport, ADR-0065): each disk's facts as read, each fact
   * `{state, reason?, value?}` with state read, unknown, unsupported or unavailable. The server judges them.
   */
  async hardware(report: { disks: unknown[] }): Promise<void> {
    await this.post("/api/agent/v1/hardware", report);
  }

  /**
   * A heartbeat (agentproto.HeartbeatRequest) with the facts given, and what else the agent reports with it: the
   * Defender state and the installed files' hashes (ADR-0070). Returns the server's answer.
   */
  async heartbeatWith(request: { facts: unknown; defender?: unknown; installedFiles?: unknown; caps?: string[] }): Promise<{ defender?: { enabled: boolean }; trust?: unknown; heartbeatSeconds?: number }> {
    return (await (await this.post("/api/agent/v1/heartbeat", request)).json()) as { defender?: { enabled: boolean }; trust?: unknown; heartbeatSeconds?: number };
  }

  /**
   * Reports a structured run (ADR-0067): the JSON lines the registry builtin wrote, base64 as the agent sends them. This
   * agent is a stand-in: it does not run the builtin, which is tested on the Windows runners and on a real computer; the
   * lines are what the real builtin writes.
   */
  async resulted(runId: string, lines: unknown[], status: "succeeded" | "failed" = "succeeded"): Promise<void> {
    const now = new Date().toISOString();
    await this.post(`/api/agent/v1/jobs/${runId}/result`, {
      status,
      exitCode: status === "succeeded" ? 0 : 1,
      stdout: "",
      stderr: "",
      stdoutTruncated: false,
      stderrTruncated: false,
      error: "",
      startedAt: now,
      finishedAt: now,
      result: Buffer.from(lines.map((l) => JSON.stringify(l)).join("\n") + "\n").toString("base64"),
      agentVersion: "0.6.0-e2e",
    });
  }

  /** Reports that the run ended with exit code 0 and this output, and the program it started when given. */
  async succeeded(runId: string, stdout: string, interpreter?: Interpreter): Promise<void> {
    const now = new Date().toISOString();
    await this.post(`/api/agent/v1/jobs/${runId}/result`, {
      status: "succeeded",
      exitCode: 0,
      stdout,
      stderr: "",
      stdoutTruncated: false,
      stderrTruncated: false,
      error: "",
      startedAt: now,
      finishedAt: now,
      ...(interpreter ? { interpreter } : {}),
    });
  }
}
