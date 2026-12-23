// The console upgrade: the last published release, installed by scripts/e2e/console-upgrade.sh,
// is set up in its own console; a Linux machine runs its install command; an organization's site,
// device group and a script are written. Then an administrator upgrades it to the build under test
// on Settings → Updates and follows it. The new version must report itself, keep every record and
// the audit chain, and the machine's agent must check in again and move to the new build.
//
// The steps before the upgrade drive the previous release's console, so a change to those pages
// reaches this test only once it is released.

import { execFileSync } from "node:child_process";
import { expect, test, type Page } from "@playwright/test";
import { enrollAuthenticator, nextCode } from "../e2e/authenticator";

const env = (name: string) => process.env[name] ?? "";
const host = env("EASYRMM_UPGRADE_HOST");
const hostname = env("EASYRMM_UPGRADE_HOSTNAME");
const setupToken = env("EASYRMM_UPGRADE_SETUP_TOKEN");
const FROM = env("EASYRMM_UPGRADE_FROM");
const TO = env("EASYRMM_UPGRADE_TO");
const ADMIN = { name: "Morgan Patel", email: "morgan@example.com", password: "orchard signal calmly 58" };
const ORG = "Fabrikam Logistics";
const SITE = "Main warehouse";
const GROUP = { name: "Loading dock", description: "Written before the upgrade." };
const SCRIPT = { name: "Upgrade marker", body: "echo written-before-the-upgrade\n" };

test.describe.configure({ mode: "serial" });

let admin: Page;
let deviceId = "";
let scriptId = "";
let groupsPath = "";

test.beforeAll(async ({ browser }) => {
  for (const name of ["HOST", "HOSTNAME", "SETUP_TOKEN", "FROM", "TO"]) expect(env(`EASYRMM_UPGRADE_${name}`), name).not.toBe("");
  admin = await (await browser.newContext()).newPage();
});
test.afterAll(async () => {
  await admin.context().close();
});

/** Calls EasyRMM's API from the administrator's page, as the console does. Null while the server does not answer. */
async function tryApi<T>(method: "GET" | "POST", path: string, data?: unknown): Promise<{ status: number; body: T } | null> {
  return admin
    .evaluate(
      async ({ method, path, data }) => {
        try {
          const headers: Record<string, string> = { Accept: "application/json" };
          if (method !== "GET") {
            const session = await fetch("/api/v1/auth/session", { credentials: "same-origin" });
            headers["X-CSRF-Token"] = ((await session.json()) as { csrfToken: string }).csrfToken;
            headers["Content-Type"] = "application/json";
          }
          const res = await fetch(path, { method, headers, credentials: "same-origin", body: data === undefined ? undefined : JSON.stringify(data) });
          return { status: res.status, body: JSON.parse((await res.text()) || "null") };
        } catch {
          return null;
        }
      },
      { method, path, data },
    )
    .catch(() => null) as Promise<{ status: number; body: T } | null>;
}

async function api<T>(method: "GET" | "POST", path: string, data?: unknown): Promise<T> {
  const r = await tryApi<T>(method, path, data);
  expect(r !== null && r.status < 300, `${method} ${path}: ${r ? `${r.status} ${JSON.stringify(r.body)}` : "no answer"}`).toBe(true);
  return r!.body;
}

type Device = { id: string; hostname: string; lastSeenAt: string | null; agent: { version: string; online: boolean; lastSeenAt: string | null } | null };
type Attempt = { action: string; to?: string; step: string; result: string; reason?: string; ended?: string };
type Updater = {
  installed: boolean;
  version: string;
  running?: string;
  previous?: string;
  attempt?: Attempt;
  request?: { action: string; state: string; reason?: string };
  rollback?: { to: string };
};

test("the previous release is set up, and a machine reports to it", async () => {
  const page = admin;
  await page.goto("/");
  await expect(page).toHaveURL(/\/setup$/);
  await page.getByLabel(/^Setup token/).fill(setupToken);
  await page.getByLabel(/^First organization/).fill(ORG);
  await page.getByLabel(/^Your name/).fill(ADMIN.name);
  await page.getByLabel(/^Email/).fill(ADMIN.email);
  await page.getByLabel(/^Password/).fill(ADMIN.password);
  await page.getByLabel(/^Confirm password/).fill(ADMIN.password);
  await page.getByRole("button", { name: "Create administrator" }).click();
  await expect(page).toHaveURL(/\/login$/);
  await page.getByLabel(/^Password/).fill(ADMIN.password);
  await page.getByRole("button", { name: "Sign in" }).click();
  await expect(page).toHaveURL(/\/login\/mfa-setup$/);
  await enrollAuthenticator(page, ADMIN.email);
  await expect(page.getByRole("heading", { name: "Dashboard" })).toBeVisible();

  await page.getByRole("navigation", { name: "Main" }).getByRole("link", { name: "Organizations" }).click();
  await page.getByRole("link", { name: ORG }).click();
  await page.getByRole("button", { name: "Add site" }).click();
  const site = page.getByRole("dialog", { name: "New site" });
  await site.getByLabel(/^Name/).fill(SITE);
  await site.getByRole("button", { name: "Create site" }).click();
  await expect(page.getByRole("heading", { name: SITE })).toBeVisible();

  await page.goto("/devices");
  await page.getByRole("link", { name: "Add devices" }).first().click();
  await page.getByLabel(/^Site/).selectOption({ label: SITE });
  await page.getByLabel(/^Token name/).fill("Upgrade test");
  await page.getByLabel("Device limit").fill("1");
  await page.getByRole("button", { name: "Create token" }).click();
  await page.getByRole("radio", { name: "Linux" }).click();
  const command = await page.locator("pre", { hasText: "install.sh" }).innerText();
  const out = execFileSync("docker", ["exec", host, "sh", "-c", command], { encoding: "utf8", timeout: 240_000 });
  expect(out).toContain("The agent is running as easyrmm-agent.service.");
  await expect
    .poll(
      async () => {
        const list = await api<{ items: Device[] }>("GET", `/api/v1/devices?q=${encodeURIComponent(hostname)}`);
        deviceId = list.items.find((d) => d.hostname === hostname)?.id ?? "";
        return deviceId;
      },
      { message: "the machine appears in EasyRMM", timeout: 120_000, intervals: [2_000] },
    )
    .not.toBe("");
});

test("records are written before the upgrade", async () => {
  const orgs = await api<{ items: { id: string; name: string }[] }>("GET", "/api/v1/organizations");
  const org = orgs.items.find((o) => o.name === ORG)!;
  const sites = await api<{ items: { id: string; name: string }[] }>("GET", `/api/v1/organizations/${org.id}/sites`);
  groupsPath = `/api/v1/sites/${sites.items.find((s) => s.name === SITE)!.id}/device-groups`;
  await api("POST", groupsPath, GROUP);
  const script = await api<{ id: string }>("POST", "/api/v1/scripts", {
    organizationId: org.id,
    siteId: null,
    name: SCRIPT.name,
    description: "",
    shell: "bash",
    pwshFallback: false,
    body: SCRIPT.body,
    timeoutSeconds: 60,
    category: "",
  });
  scriptId = script.id;
});

test("the administrator upgrades from Settings → Updates", async () => {
  test.setTimeout(30 * 60_000);
  const page = admin;
  await page.goto("/settings?tab=deployment");
  await page.getByRole("button", { name: "Check now" }).click();
  const offered = page.getByTestId(`release-${TO}`);
  await expect(offered, "the updater lists the build, verified").toContainText("Verified", { timeout: 120_000 });
  await offered.getByRole("button", { name: `Upgrade to ${TO}` }).click();
  await page.getByRole("dialog", { name: `Upgrade to ${TO}` }).getByRole("button", { name: "Upgrade", exact: true }).click();

  // The upgrade asks for the second factor again when the sign-in is no longer fresh (ADR-0055).
  const requested = page.getByText(`Upgrade to ${TO} requested`);
  const stepUp = page.getByRole("dialog", { name: "Confirm it is you" });
  await expect(requested.or(stepUp).first()).toBeVisible();
  if (await stepUp.isVisible()) {
    await stepUp.getByLabel(/Code from your authenticator app/).fill(await nextCode(page, ADMIN.email));
    await stepUp.getByRole("button", { name: "Confirm" }).click();
    await expect(requested).toBeVisible();
  }

  // The server stops and starts meanwhile: no answer is expected then, a refusal or a failed attempt is not.
  let last: Updater | undefined;
  await expect
    .poll(
      async () => {
        const r = await tryApi<Updater>("GET", "/api/v1/updater/status");
        if (r?.status !== 200) return "no answer";
        last = r.body;
        if (last.request?.action === "upgrade" && last.request.state === "refused") throw new Error(`refused: ${last.request.reason}`);
        const a = last.attempt;
        if (a?.to !== TO) return "waiting for the updater";
        if (a.result !== "running" && a.result !== "succeeded") throw new Error(`the upgrade ended ${a.result} at ${a.step}: ${a.reason}`);
        return a.result;
      },
      { message: "the upgrade succeeds", timeout: 25 * 60_000, intervals: [5_000] },
    )
    .toBe("succeeded")
    .catch((e: Error) => {
      throw new Error(`${e.message}\nLast status: ${JSON.stringify(last)}`);
    });
});

test("the new version reports itself and kept the data", async () => {
  const page = admin;
  // Loads the new console; the session outlives the restart.
  await page.goto("/settings?tab=deployment");
  await expect(page.getByText("Succeeded", { exact: true })).toBeVisible();
  const s = await api<Updater>("GET", "/api/v1/updater/status");
  expect(s).toMatchObject({ installed: true, version: TO, running: TO, previous: FROM, rollback: { to: FROM } });

  const groups = await api<{ items: { name: string; description: string }[] }>("GET", groupsPath);
  expect(groups.items).toEqual([expect.objectContaining(GROUP)]);
  const script = await api<{ name: string; body: string }>("GET", `/api/v1/scripts/${scriptId}`);
  expect(script).toMatchObject(SCRIPT);
  const orgs = await api<{ items: { name: string }[] }>("GET", "/api/v1/organizations");
  expect(orgs.items.map((o) => o.name)).toContain(ORG);
  const audit = await api<{ checked: number; firstBadId?: number }>("GET", "/api/v1/audit/verify");
  expect(audit.firstBadId, "the audit chain").toBeUndefined();
  expect(audit.checked).toBeGreaterThan(0);
  const entries = await api<{ items: { action: string }[] }>("GET", "/api/v1/audit?action=updater.upgrade_requested");
  expect(entries.items.map((e) => e.action)).toContain("updater.upgrade_requested");
});

test("the machine's agent checks in again and takes the new build", async () => {
  test.setTimeout(25 * 60_000);
  const s = await api<Updater>("GET", "/api/v1/updater/status");
  const upgraded = Date.parse(s.attempt!.ended!);
  let device: Device | undefined;
  await expect
    .poll(
      async () => {
        device = await api<Device>("GET", `/api/v1/devices/${deviceId}`);
        return Date.parse(device.agent?.lastSeenAt ?? "") > upgraded;
      },
      { message: "the agent checks in after the upgrade", timeout: 7 * 60_000, intervals: [5_000] },
    )
    .toBe(true);
  expect(device!.hostname).toBe(hostname);
  await expect
    .poll(
      async () => {
        device = await api<Device>("GET", `/api/v1/devices/${deviceId}`);
        return device.agent?.version;
      },
      { message: "the agent updates itself to the new build", timeout: 16 * 60_000, intervals: [10_000] },
    )
    .toBe(TO);
  expect(device!.agent!.online).toBe(true);
});
