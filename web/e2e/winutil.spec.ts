// ADR-0109 in the browser, against the server console.spec.ts leaves behind: a Windows computer's WinUtil tab is drawn from
// the catalog the server pinned; applying an item asks first, sends keys only, and the agent is given the runner with the
// request in front of it; the state the agent reports is what the tab then shows (and undo reads the original values the
// apply kept); one run is open at a time; an item that can break something needs the computer's name. The agent's answers are
// what the runner prints (written here, as no Windows runs in this suite).

import { expect, test, type Page } from "@playwright/test";
import type { Agent, JobPayload } from "./agent";
import { nextCode } from "./authenticator";
import { enrollDevices } from "./enroll";

const ADMIN = { email: "alex@example.com", password: "harbor lantern quietly 42" };
const ACCEPTS = ["job.pwsh", "job.params"];
const PREFIX = "EASYRMM-WINUTIL-RESULT-V1 ";

let admin: Page;
let agent: Agent;
let csrf = "";
/** Runs the agent has been given and not answered (a run that is still going). */
const held: JobPayload[] = [];
/** The requests the agent was given, decoded, in order. */
const requests: { action: string; items: { key: string; probe?: string; saved?: unknown }[]; restorePoint?: unknown }[] = [];
let holdNext = false;
let stop = false;
let loop: Promise<void> = Promise.resolve();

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
  await loop;
  await admin.context().close();
});

function decode(job: JobPayload) {
  const first = job.script.split("\n", 1)[0] ?? "";
  const b64 = /^\$EasyRmmRequest = '([A-Za-z0-9+/=]+)'$/.exec(first)?.[1] ?? "";
  return JSON.parse(Buffer.from(b64, "base64").toString("utf8")) as (typeof requests)[number];
}

/** What the runner prints for a request: each item as the action leaves it. */
function resultFor(req: (typeof requests)[number]): string {
  const state = req.action === "undo" ? "off" : "on";
  const items = req.items.map((i) =>
    req.action === "apply"
      ? { key: i.key, state, saved: [{ k: "r", s: "M", p: "HKEY_LOCAL_MACHINE\\SOFTWARE\\x", n: "Value", x: true, t: "DWord", v: "1" }] }
      : req.action === "check" && i.probe
        ? { key: i.probe, state: i.probe.endsWith("#Cloudflare") ? "on" : "off" }
        : { key: i.key, state },
  );
  return `output\n${PREFIX}${JSON.stringify({ ok: true, action: req.action, catalog: "e2e", items })}\n`;
}

async function answerLoop() {
  while (!stop) {
    try {
      for (const job of await agent.poll(ACCEPTS)) await answer(job);
    } catch {
      if (!stop) await new Promise((r) => setTimeout(r, 500));
    }
  }
}

async function answer(job: JobPayload) {
  if (!(await agent.start(job.runId))) return;
  if (job.script.startsWith("$EasyRmmRequest = '")) {
    const req = decode(job);
    requests.push(req);
    if (holdNext) {
      holdNext = false;
      held.push(job);
      return;
    }
    await agent.succeeded(job.runId, resultFor(req));
  } else {
    await agent.succeeded(job.runId, "installed\n");
  }
}

async function post(path: string, data: unknown) {
  return admin.request.post(`/api/v1/devices/${agent.deviceId}/${path}`, { headers: { "X-CSRF-Token": csrf }, data });
}

const apply = (keys: string[], extra: Record<string, unknown> = {}) => ({
  action: "apply", items: keys.map((key) => ({ key })), restorePoint: false, confirm: { agreed: true }, ...extra,
});

test("the tab is drawn from the pinned catalog, and applying an item sends keys only", async () => {
  agent = (await enrollDevices(admin, "WinUtil spec", [{ hostname: "dt-winutil-01", platform: "windows" }], { poll: false }))[0]!;
  await agent.heartbeatWith({ facts: { hostname: "dt-winutil-01", os: "Microsoft Windows 11 Pro", platform: "windows", arch: "amd64", agentVersion: "0.6.0-e2e" } });
  loop = answerLoop();
  await expect
    .poll(async () => ((await (await admin.request.get(`/api/v1/devices/${agent.deviceId}`)).json()) as { agent: { accepts: string[] | null } }).agent.accepts)
    .toEqual(expect.arrayContaining(["job.pwsh"]));

  const catalog = (await (await admin.request.get("/api/v1/winutil/catalog")).json()) as { catalog: string; items: { key: string }[]; apps: unknown[] };
  expect(catalog.catalog).toMatch(/^\d{2}\.\d{2}\.\d{2}$/);
  expect(catalog.items.length).toBeGreaterThan(100);
  expect(JSON.stringify(catalog)).not.toContain("InvokeScript");

  await admin.goto(`/devices/${agent.deviceId}?tab=winutil`);
  await expect(admin.getByText(`release ${catalog.catalog}`, { exact: false })).toBeVisible();
  await expect(admin.getByText("Telemetry - Disable")).toBeVisible();
  await admin.getByRole("checkbox", { name: "Choose Telemetry - Disable" }).check();
  await admin.getByRole("button", { name: "Apply" }).click();
  const dialog = admin.getByRole("dialog");
  await expect(dialog.getByRole("button", { name: "Apply" })).toBeDisabled();
  await dialog.getByRole("checkbox", { name: /I have read/ }).check();
  await dialog.getByRole("button", { name: "Apply" }).click();

  // The agent was given the runner, with the request in front of it, and nothing the console typed.
  await expect.poll(() => requests.length, { timeout: 30_000 }).toBe(1);
  expect(requests[0]).toMatchObject({ action: "apply", items: [{ key: "WPFTweaksTelemetry" }] });
  const row = admin.getByText("Telemetry - Disable").locator("xpath=ancestor::li");
  await expect(row.getByText("On", { exact: true })).toBeVisible({ timeout: 30_000 });
});

test("undo is given what the apply kept, and the state goes off", async () => {
  const r = await post("winutil/runs", { action: "undo", items: [{ key: "WPFTweaksTelemetry" }], restorePoint: false, confirm: { agreed: true } });
  expect(r.status(), await r.text()).toBe(202);
  await expect.poll(() => requests.length, { timeout: 30_000 }).toBe(2);
  expect(requests[1]).toMatchObject({ action: "undo" });
  expect(JSON.stringify(requests[1]!.items[0])).toContain('"saved"');
  await admin.goto(`/devices/${agent.deviceId}?tab=winutil`);
  const row = admin.getByText("Telemetry - Disable").locator("xpath=ancestor::li");
  await expect(row.getByText("Off", { exact: true })).toBeVisible({ timeout: 30_000 });
});

test("the server refuses what it must: an unknown key, no agreement, a dangerous item without the name, a second run", async () => {
  const unknown = await post("winutil/runs", apply(["NotAnItem"]));
  expect(unknown.status()).toBe(422);
  const noAgree = await post("winutil/runs", apply(["WPFTweaksTelemetry"], { confirm: { agreed: false } }));
  expect(noAgree.status()).toBe(422);
  const noName = await post("winutil/runs", apply(["WPFTweaksRemoveEdge"]));
  expect(noName.status()).toBe(422);
  const before = requests.length;

  holdNext = true;
  const first = await post("winutil/runs", apply(["WPFToggleShowExt"]));
  expect(first.status(), await first.text()).toBe(202);
  await expect.poll(() => held.length, { timeout: 30_000 }).toBe(1);
  const second = await post("winutil/runs", apply(["WPFToggleHiddenFiles"]));
  expect(second.status()).toBe(409);
  expect(((await second.json()) as { error: { code: string } }).error.code).toBe("winutil_busy");
  // The state says so, and the tab holds its buttons.
  const state = (await (await admin.request.get(`/api/v1/devices/${agent.deviceId}/winutil`)).json()) as { busy: boolean };
  expect(state.busy).toBe(true);

  for (const job of held.splice(0)) await agent.succeeded(job.runId, resultFor(decode(job)));
  await expect.poll(async () => ((await (await admin.request.get(`/api/v1/devices/${agent.deviceId}/winutil`)).json()) as { busy: boolean }).busy, { timeout: 30_000 }).toBe(false);
  expect(requests.length).toBe(before + 1);
});

test("a check records what the agent read, and a combo item shows the setting that reads as on", async () => {
  const r = await post("winutil/runs", { action: "check", items: [{ key: "WPFchangedns" }], restorePoint: false, confirm: { agreed: false } });
  expect(r.status(), await r.text()).toBe(202);
  // The stand-in agent reads Cloudflare's servers as on; the server keeps the setting that read as on.
  await expect
    .poll(
      async () => {
        const s = (await (await admin.request.get(`/api/v1/devices/${agent.deviceId}/winutil`)).json()) as { items: { key: string; state: string; choice?: string }[] };
        return s.items.find((i) => i.key === "WPFchangedns");
      },
      { timeout: 30_000 },
    )
    .toMatchObject({ state: "on", choice: "Cloudflare" });
});

test("applications are package jobs", async () => {
  const r = await post("winutil/apps", { manager: "winget", apps: ["7zip"] });
  expect(r.status(), await r.text()).toBe(202);
  const body = (await r.json()) as { jobs: { kind: string; scriptName: string }[] };
  expect(body.jobs).toHaveLength(1);
  expect(body.jobs[0]!.kind).toBe("software");
  expect(body.jobs[0]!.scriptName).toContain("7zip.7zip");
  const bad = await post("winutil/apps", { manager: "winget", apps: ["nope"] });
  expect(bad.status()).toBe(422);
});
