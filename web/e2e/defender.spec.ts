// ADR-0074 in the browser, against the server console.spec.ts leaves behind: a Windows computer with the Defender
// role and an agent of its own. The Security tab reads its protection settings by itself and draws a setting Group
// Policy owns with a lock; the server refuses a change to it with 409 managed_by_policy before any job exists; and a
// second scan is refused with 409 scan_running while one is on its way. The agent's answers are what Defender's
// scripts print (written here, as no Windows runs in this suite).

import { expect, test, type Page } from "@playwright/test";
import type { Agent, JobPayload } from "./agent";
import { nextCode } from "./authenticator";
import { enrollDevices } from "./enroll";

const ADMIN = {
  email: "alex@example.com",
  password: "harbor lantern quietly 42",
};
const ACCEPTS = ["job.pwsh", "job.params"];
const line = (data: unknown) => `EASYRMM-WINMOD-RESULT-V1 ${JSON.stringify({ ok: true, version: 1, data, error: null })}\n`;

const STATUS = {
  antivirusEnabled: true, antispywareEnabled: true, realTimeProtectionEnabled: true, behaviorMonitorEnabled: true,
  ioavProtectionEnabled: true, onAccessProtectionEnabled: true, nisEnabled: true, tamperProtected: false,
  runningMode: "Normal", computerState: 0, engineVersion: "1.1.24090.11", productVersion: "4.18.24090.11",
  serviceVersion: "4.18.24090.11", signatureVersion: "1.421.1.0", signatureUpdatedAt: "2026-11-26T08:00:00Z",
  signatureAgeDays: 0, quickScanAgeDays: 1, fullScanAgeDays: null,
};
const PREFERENCES = {
  tamperProtected: false,
  fields: [
    { name: "MAPSReporting", group: "cloud", value: 2, supported: true, managedBy: "group_policy" },
    { name: "DisableRealtimeMonitoring", group: "protection", value: false, supported: true, managedBy: null },
    { name: "ScanScheduleDay", group: "schedule", value: 0, supported: true, managedBy: null },
  ],
};

let admin: Page;
let agent: Agent;
let csrf = "";
/** Runs the agent has been given and not answered (a scan that is still going). */
const held: JobPayload[] = [];
let stop = false;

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
  csrf = ((await (await admin.request.get("/api/v1/auth/session")).json()) as { csrfToken: string }).csrfToken;
});
test.afterAll(async () => {
  stop = true;
  await loop; // the loop ends before the context closes
  await admin.context().close();
});

/** The agent's side: starts each job it is given and answers the reads; a scan is held until the test finishes it. */
let loop: Promise<void> = Promise.resolve();
async function answerLoop() {
  while (!stop) {
    try {
      for (const job of await agent.poll(ACCEPTS)) await answer(job);
    } catch {
      // The spec's own calls share this request context; a call that fails under the loop is retried by the next poll.
      if (!stop) await new Promise((r) => setTimeout(r, 500));
    }
  }
}

async function answer(job: JobPayload) {
  if (!(await agent.start(job.runId))) return;
  if (job.script.includes("Start-MpScan")) {
    held.push(job);
  } else if (job.script.includes("Get-MpComputerStatus") && job.script.includes("antivirusEnabled")) {
    await agent.succeeded(job.runId, line(STATUS));
  } else if (job.script.includes("MAPSReporting") && job.script.includes("managedBy")) {
    await agent.succeeded(job.runId, line(PREFERENCES));
  } else {
    await agent.succeeded(job.runId, `EASYRMM-WINMOD-RESULT-V1 ${JSON.stringify({ ok: false, version: 1, data: null, error: { code: "command_failed", message: "Not part of this spec." } })}\n`);
  }
}

async function post(action: string, params: Record<string, unknown>) {
  return admin.request.post(`/api/v1/devices/${agent.deviceId}/winmod/defender.${action}`, { headers: { "X-CSRF-Token": csrf }, data: { params } });
}

test("the Security tab reads the protection settings by itself and locks one that Group Policy owns", async () => {
  agent = (await enrollDevices(admin, "Defender spec", [{ hostname: "dt-defender-01", platform: "windows" }], { poll: false }))[0]!;
  const facts = { hostname: "dt-defender-01", os: "Windows Server 2025", platform: "windows", arch: "amd64", agentVersion: "0.6.0-e2e" };
  await agent.heartbeatWith({ facts: { ...facts, roles: [{ name: "defender", state: "present" }] } });
  loop = answerLoop();
  await expect
    .poll(async () => ((await (await admin.request.get(`/api/v1/devices/${agent.deviceId}`)).json()) as { agent: { accepts: string[] | null } }).agent.accepts)
    .toEqual(expect.arrayContaining(ACCEPTS));

  await admin.goto(`/devices/${agent.deviceId}?tab=security`);
  await expect(admin.getByRole("button", { name: /Read now/ })).toHaveCount(0);
  await expect(admin.getByText("Managed by Group Policy").first()).toBeVisible({ timeout: 30_000 });
});

test("the server refuses a change to a setting Group Policy owns with 409 managed_by_policy, and allows one nobody owns", async () => {
  const refused = await post("preferences_set", { field: "MAPSReporting", value: "2" });
  expect(refused.status()).toBe(409);
  expect(((await refused.json()) as { error: { code: string } }).error.code).toBe("managed_by_policy");

  const allowed = await post("preferences_set", { field: "ScanScheduleDay", value: "3" });
  expect(allowed.status(), await allowed.text()).toBeLessThan(300);
});

test("a second scan is refused with 409 scan_running while the first is on its way, and allowed once it ends", async () => {
  const first = await post("scan_quick", {});
  expect(first.status(), await first.text()).toBeLessThan(300);
  for (const action of ["scan_quick", "scan_full"]) {
    const second = await post(action, {});
    expect(second.status()).toBe(409);
    expect(((await second.json()) as { error: { code: string } }).error.code).toBe("scan_running");
  }
  // The agent finishes the scan; the computer is free again.
  await expect.poll(() => held.length, { timeout: 30_000 }).toBeGreaterThan(0);
  for (const job of held.splice(0)) await agent.succeeded(job.runId, line({ scanType: "quick", finishedAt: new Date().toISOString() }));
  await expect
    .poll(async () => (await post("scan_full", {})).status(), { timeout: 30_000 })
    .toBeLessThan(300);
});
