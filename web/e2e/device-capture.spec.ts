// ADR-0107 in the browser, against the server console.spec.ts leaves behind: a Linux computer's Packet capture tab. The
// administrator opens it, the console asks the agent for its interfaces, a capture is started (with the second factor the
// dialog asks for), the computer's agent (this suite's stand-in, which signs as the real one does) uploads a capture file in
// gzip chunks as the real agent would, and the console lists it as Ready, downloads it and deletes it. The agent's tcpdump is
// tested in Go; sharkd runs in its own container in a deployment and not here, so opening the capture is checked to say so.

import { createHash } from "node:crypto";
import { gzipSync } from "node:zlib";
import { expect, test, type Page } from "@playwright/test";
import { type Agent, type JobPayload } from "./agent";
import { nextCode } from "./authenticator";
import { enrollDevices } from "./enroll";

const ADMIN = { email: "alex@example.com", password: "harbor lantern quietly 42" };
const ACCEPTS = ["job.params", "job.native", "job.native.lane", "capture.v1"];
const PREFIX = "EASYRMM-WINMOD-RESULT-V1 ";

let admin: Page;
let agent: Agent;
test.describe.configure({ mode: "serial" });
test.beforeAll(async ({ browser }) => {
  admin = await (await browser.newContext()).newPage();
  await admin.goto("/login");
  await admin.getByLabel(/^Email/).fill(ADMIN.email);
  await admin.getByLabel(/^Password/).fill(ADMIN.password);
  await admin.getByRole("button", { name: "Sign in" }).click();
  await admin.getByLabel(/^Verification code/).fill(await nextCode(admin, ADMIN.email));
  await admin.getByRole("button", { name: "Verify" }).click();
  await expect(admin).toHaveURL(/\/$/);
});
test.afterAll(async () => {
  await admin.context().close();
});

async function stepUp(page: Page) {
  const dialog = page.getByRole("dialog", { name: "Confirm it is you" });
  if (await dialog.waitFor({ state: "visible", timeout: 5_000 }).then(() => true, () => false)) {
    await dialog.getByLabel(/Code from your authenticator app/).fill(await nextCode(page, ADMIN.email));
    await dialog.getByRole("button", { name: "Confirm" }).click();
  }
}

/** The next job for the agent, polled until it comes. */
async function nextJob(within = 30_000): Promise<JobPayload> {
  const until = Date.now() + within;
  while (Date.now() < until) {
    const [job] = await agent.poll(ACCEPTS);
    if (job) return job;
  }
  throw new Error("no job came for the agent");
}

const line = (data: unknown) => PREFIX + JSON.stringify({ ok: true, version: 1, data }) + "\n";

/** A classic pcap of three packets: enough bytes to check the upload and the download. */
function pcap(): Buffer {
  const header = Buffer.alloc(24);
  header.writeUInt32LE(0xa1b2c3d4, 0);
  header.writeUInt16LE(2, 4);
  header.writeUInt16LE(4, 6);
  header.writeUInt32LE(65535, 16);
  header.writeUInt32LE(1, 20);
  const packets = [0, 1, 2].map((i) => {
    const body = Buffer.alloc(60, i + 1);
    const rec = Buffer.alloc(16);
    rec.writeUInt32LE(1_700_000_000 + i, 0);
    rec.writeUInt32LE(body.length, 8);
    rec.writeUInt32LE(body.length, 12);
    return Buffer.concat([rec, body]);
  });
  return Buffer.concat([header, ...packets]);
}

test("a Linux computer's Packet capture tab lists its interfaces, starts a capture and receives the file", async () => {
  const page = admin;
  [agent] = (await enrollDevices(page, "Capture console", [{ hostname: "dt-capture", platform: "linux" }], { poll: false })) as [Agent];
  await page.goto(`/devices/${agent.deviceId}`);
  // The tab is offered once the agent says it can capture.
  const tab = page.getByRole("tab", { name: "Packet capture" });
  await agent.poll(ACCEPTS).catch(() => undefined);
  await page.reload();
  await tab.click();
  await expect(page.getByText("Asking the computer for its network interfaces")).toBeVisible();

  // The console asked the agent for its interfaces; the agent answers like the real one.
  const probe = await nextJob();
  expect(probe.shell).toBe("native");
  expect(probe.script).toBe("capture.interfaces");
  expect(await agent.start(probe.runId)).toBe(true);
  await agent.succeeded(
    probe.runId,
    line({ tool: "tcpdump", present: true, interfaces: [{ id: "any", name: "any", description: "All interfaces", up: true }, { id: "eth0", name: "eth0", addresses: ["10.0.0.5/24"], up: true }] }),
  );
  await expect(page.getByLabel("Interface")).toBeEnabled({ timeout: 20_000 });
  await page.getByLabel("Interface").selectOption("eth0");
  await page.getByLabel("Stop after").selectOption("60");
  await page.getByLabel("Host").fill("10.0.0.9");
  await page.getByLabel("Port").fill("443");
  await page.getByLabel("Protocol").selectOption("tcp");
  await page.getByRole("button", { name: "Start capture" }).click();
  await stepUp(page);
  await expect(page.getByText("Capturing")).toBeVisible();

  // The job carries the signed parameters the agent enforces.
  const run = await nextJob();
  expect(run.script).toBe("capture.run");
  const params = run.params as { captureId: string; interface: string; host: string; port: number; protocol: string; durationSeconds: number; maxBytes: number };
  expect(params).toMatchObject({ interface: "eth0", host: "10.0.0.9", port: 443, protocol: "tcp", durationSeconds: 60 });
  expect(await agent.start(run.runId)).toBe(true);

  // A second capture on the same computer is refused while this one runs.
  const refused = await page.request.post(`/api/v1/devices/${agent.deviceId}/captures`, { data: { interfaceId: "eth0" }, headers: { "X-CSRF-Token": await csrf(page) } });
  expect([409, 401, 422]).toContain(refused.status());

  // The agent asks where it stands, then sends the file in two chunks, the first sent again as after a lost answer.
  const id = params.captureId;
  const status = await agent.signed("GET", `/api/agent/v1/captures/${id}`);
  expect(await status.json()).toEqual({ state: "running", received: 0 });
  const file = pcap();
  const first = file.subarray(0, 100);
  const chunk = (b: Buffer, offset: number) => agent.signed("POST", `/api/agent/v1/captures/${id}/data?offset=${offset}`, gzipSync(b));
  expect((await chunk(first, 0)).status()).toBe(204);
  expect((await chunk(first, 0)).status()).toBe(409);
  expect(await (await agent.signed("GET", `/api/agent/v1/captures/${id}`)).json()).toEqual({ state: "uploading", received: 100 });
  expect((await chunk(file.subarray(100), 100)).status()).toBe(204);
  const done = await agent.signed(
    "POST",
    `/api/agent/v1/captures/${id}/done`,
    Buffer.from(JSON.stringify({ size: file.length, sha256: createHash("sha256").update(file).digest("hex"), packets: 3, ended: "duration" })),
  );
  expect(done.status()).toBe(204);
  await agent.succeeded(run.runId, line({ bytes: file.length, sha256: "", packets: 3, ended: "duration" }));

  await expect(page.getByText("Ready")).toBeVisible({ timeout: 20_000 });
  await expect(page.getByText("Reached its time limit")).toBeVisible();
  await expect(page.getByText("host 10.0.0.9 and port 443 and tcp")).toBeVisible();

  // The download is the file, byte for byte.
  const download = await page.request.get(`/api/v1/captures/${id}/download`);
  expect(download.status()).toBe(200);
  expect(download.headers()["content-disposition"]).toContain(".pcap");
  expect(Buffer.from(await download.body()).equals(file)).toBe(true);

  // Without sharkd in this suite's server the viewer says so, rather than hanging.
  await page.getByRole("button", { name: "Open" }).click();
  await stepUp(page);
  await expect(page.getByText("The packet viewer is not running.")).toBeVisible();
  await page.getByRole("button", { name: "Captures" }).click();

  // Delete: the row goes, and the audit log keeps what was done.
  await page.getByRole("button", { name: /Delete the capture of eth0/ }).click();
  await page.getByRole("dialog").getByRole("button", { name: "Delete" }).click();
  await stepUp(page);
  await expect(page.getByText("No captures yet")).toBeVisible();
  expect((await page.request.get(`/api/v1/captures/${id}`)).status()).toBe(404);
  const audit = await (await page.request.get(`/api/v1/audit?limit=100`)).json();
  const actions = new Set((audit.items as { action: string }[]).map((e) => e.action));
  for (const a of ["capture.start", "capture.finished", "capture.download", "capture.view", "capture.delete"]) expect(actions.has(a), a).toBe(true);
});

async function csrf(page: Page): Promise<string> {
  return ((await (await page.request.get("/api/v1/auth/session")).json()) as { csrfToken: string }).csrfToken;
}
