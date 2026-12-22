// A computer with an encrypted volume, for the keystore's browser story: it enrolls, takes its organization's escrow
// key from a heartbeat, reports its recovery-password protectors and uploads a sealed one, on the agent's own signed
// routes (web/e2e/agent.ts). The sealing is bin/easyrmm-escrowseal, which makes the password itself and never prints it.

import { execFileSync } from "node:child_process";
import { expect, type Page } from "@playwright/test";
import { Agent, deviceKey } from "../e2e/agent";

const SEAL = new URL("../../bin/easyrmm-escrowseal", import.meta.url).pathname;
const VOLUME = "\\\\?\\Volume{11111111-1111-1111-1111-111111111111}\\";
/** The recovery password that is escrowed, and one made later that is not. */
export const PROTECTOR = "{AAAAAAAA-0000-0000-0000-000000000001}";
export const LATER_PROTECTOR = "{AAAAAAAA-0000-0000-0000-000000000002}";

const facts = { hostname: "laptop-7", os: "Windows 11 Pro", platform: "windows", arch: "amd64", agentVersion: "0.6.0-e2e" };

async function post<T>(page: Page, path: string, data: unknown): Promise<T> {
  const { csrfToken } = (await (await page.request.get("/api/v1/auth/session")).json()) as { csrfToken: string };
  const res = await page.request.post(path, { headers: { "X-CSRF-Token": csrfToken }, data });
  expect(res.ok(), `POST ${path}: ${res.status()}`).toBe(true);
  return (await res.json()) as T;
}

async function send<T>(agent: Agent, path: string, body: unknown): Promise<T> {
  const res = await agent.signed("POST", path, Buffer.from(JSON.stringify(body)));
  expect(res.ok(), `POST ${path}: ${res.status()} ${await res.text()}`).toBe(true);
  return (await res.json()) as T;
}

/** Enrolls a computer in a new site of the first organization. */
export async function enrollLaptop(page: Page): Promise<Agent> {
  const orgs = (await (await page.request.get("/api/v1/organizations")).json()) as { items: { id: string }[] };
  const site = await post<{ id: string }>(page, `/api/v1/organizations/${orgs.items[0]!.id}/sites`, { name: "Head office", timezone: "UTC" });
  const token = await post<{ secret: string }>(page, `/api/v1/sites/${site.id}/enrollment-tokens`, { name: "laptop", expiresInDays: 1 });
  const key = deviceKey();
  const res = await page.request.post("/api/agent/v1/enroll", { data: { token: token.secret, publicKey: key.publicKey, facts } });
  expect(res.status()).toBe(201);
  return new Agent(page.request, ((await res.json()) as { deviceId: string }).deviceId, key.privateKey);
}

/** Reports the volume and its recovery-password protectors; returns those the server asks to have escrowed. */
export async function reportVolume(agent: Agent, protectors: string[]): Promise<string[]> {
  const answer = await send<{ need: { protectorId: string }[] }>(agent, "/api/agent/v1/escrow/volumes", {
    kind: "bitlocker",
    volumes: [{ id: VOLUME, mount: "C:", status: "encrypted", protectors: protectors.map((id) => ({ id })) }],
  });
  return answer.need.map((n) => n.protectorId);
}

/** Escrows the protector's password to the organization's key; returns the state the server gives the record. */
export async function escrow(agent: Agent, protector: string): Promise<string> {
  const beat = await send<{ escrow?: { payload: string } }>(agent, "/api/agent/v1/heartbeat", { facts, caps: ["escrow.v1"] });
  expect(beat.escrow, "the heartbeat carries the organization's escrow key").toBeTruthy();
  const key = JSON.parse(Buffer.from(beat.escrow!.payload, "base64").toString("utf8")) as { orgId: string; keyId: string; publicKey: string };
  const sealed = JSON.parse(
    execFileSync(SEAL, {
      input: JSON.stringify({ publicKey: key.publicKey, org: key.orgId, device: agent.deviceId, volume: VOLUME, protector, orgKey: key.keyId }),
      encoding: "utf8",
    }),
  ) as { enc: string; ciphertext: string; fingerprint: string };
  const answer = await send<{ state: string }>(agent, "/api/agent/v1/escrow", { volumeId: VOLUME, protectorId: protector, kind: "bitlocker", keyId: key.keyId, ...sealed });
  return answer.state;
}
