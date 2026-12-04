// The Updates page (Settings, ADR-0052 feature 4b), against the server the suite leaves behind. There is no host
// updater here: the server reads a status directory and writes a requests directory (scripts/e2e/start-server.sh puts
// both in the run directory), and this spec plays the updater by writing the files the real one writes. The real
// updater's side is tested in updater/ and drilled in scripts/drill/.

import { expect, test, type Locator, type Page } from "@playwright/test";
import { mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { nextCode } from "./authenticator";

const ADMIN = { email: "alex@example.com", password: "harbor lantern quietly 42" };
const run = join(dirname(fileURLToPath(import.meta.url)), ".run", "updater");
const statusDir = join(run, "status");
const requestsDir = join(run, "requests");

const iso = (offsetMs = 0) => new Date(Date.now() + offsetMs).toISOString();
const put = (name: string, doc: unknown) => writeFileSync(join(statusDir, name), JSON.stringify(doc));
const clear = () => {
  for (const dir of [statusDir, requestsDir]) for (const f of readdirSync(dir)) rmSync(join(dir, f), { force: true });
};
const requests = () => readdirSync(requestsDir).map((f) => JSON.parse(readFileSync(join(requestsDir, f), "utf8")) as { action: string; version?: string; by: string });

const IDLE = {
  running: "v1.0.0",
  previous: "v0.9.0",
  channel: "stable",
  updated: iso(),
  attempt: { id: "a0", action: "upgrade", by: "automatic", from: "v0.9.0", to: "v1.0.0", step: "finished", result: "succeeded", started: iso(-3_600_000), ended: iso(-3_000_000) },
  rollback: { to: "v0.9.0", since: iso(-3_000_000), until: iso(80_000_000) },
};
const RELEASES = {
  checked: iso(),
  channel: "stable",
  running: "v1.0.0",
  releases: [
    { version: "v1.2.0", kind: "release", relation: "newer", verified: false, problem: "its attestation does not match its manifest" },
    { version: "v1.1.0", kind: "release", relation: "newer", verified: true, commit: "0123456789abcdef0123", notes: "The updates page.\n- Upgrade from the console.\n<script>alert(1)</script>" },
    { version: "v1.0.0", kind: "release", relation: "running", verified: true },
  ],
};

let page: Page;
test.describe.configure({ mode: "serial" });
test.beforeAll(async ({ browser }) => {
  mkdirSync(statusDir, { recursive: true });
  mkdirSync(requestsDir, { recursive: true });
  clear();
  page = await (await browser.newContext()).newPage();
  await page.goto("/login");
  await page.getByLabel(/^Email/).fill(ADMIN.email);
  await page.getByLabel(/^Password/).fill(ADMIN.password);
  await page.getByRole("button", { name: "Sign in" }).click();
  await page.getByLabel(/^Verification code/).fill(await nextCode(page, ADMIN.email));
  await page.getByRole("button", { name: "Verify" }).click();
  await expect(page).toHaveURL(/\/$/);
});
test.afterAll(async () => {
  clear(); // leave the shared server as found
  await page.context().close();
});

/**
 * Confirms the step-up dialog when it comes up (a fresh step-up lasts five minutes, so a second request skips it).
 * It waits for whichever comes first, the dialog or the result the request ends in (`done`): isVisible does not wait,
 * so a dialog that appears a moment after the server's refusal must be waited for, not looked at.
 */
async function stepUp(done: Locator) {
  const dialog = page.getByRole("dialog", { name: "Confirm it is you" });
  await expect(dialog.or(done)).toBeVisible();
  if (await dialog.isVisible()) {
    await dialog.getByLabel(/Code from your authenticator app/).fill(await nextCode(page, ADMIN.email));
    await dialog.getByRole("button", { name: "Confirm" }).click();
  }
}

test("the page lists the releases, their notes as text, and offers only what is verified and newer", async () => {
  put("status.json", IDLE);
  put("releases.json", RELEASES);
  await page.goto("/settings?tab=deployment");
  await expect(page.getByRole("heading", { name: "Updates", level: 1 })).toBeVisible();
  const bad = page.getByTestId("release-v1.2.0");
  await expect(bad.getByText("Not verified")).toBeVisible();
  await expect(bad.getByRole("button", { name: "Upgrade to v1.2.0" })).toBeDisabled();
  const good = page.getByTestId("release-v1.1.0");
  await expect(good.getByRole("button", { name: "Upgrade to v1.1.0" })).toBeEnabled();
  await good.getByText("Release notes").click();
  await expect(good.getByText("Upgrade from the console.")).toBeVisible();
  await expect(good.getByText("<script>alert(1)</script>")).toBeVisible(); // shown, not run
  await expect(page.getByTestId("release-v1.0.0").getByRole("button")).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Roll back…" })).toBeEnabled();
});

test("Upgrade needs a step-up, files a request and an audit record, and the page follows the attempt", async () => {
  await page.getByTestId("release-v1.1.0").getByRole("button", { name: "Upgrade to v1.1.0" }).click();
  const dialog = page.getByRole("dialog", { name: "Upgrade to v1.1.0" });
  await dialog.getByRole("button", { name: "Upgrade" }).click();
  await stepUp(page.getByText(/Upgrade to v1\.1\.0 requested/));
  await expect(page.getByText(/Upgrade to v1\.1\.0 requested/)).toBeVisible();
  expect(requests()).toEqual([{ id: expect.any(String), action: "upgrade", version: "v1.1.0", by: ADMIN.email }]);
  const audit = (await (await page.request.get("/api/v1/audit?limit=20")).json()) as { items: { action: string }[] };
  expect(audit.items.map((i) => i.action)).toContain("updater.upgrade_requested");

  // The updater takes it up, reports it waiting, then works through the steps.
  clear();
  put("request.json", { id: "r1", action: "upgrade", version: "v1.1.0", by: ADMIN.email, state: "waiting", at: iso() });
  put("status.json", IDLE);
  put("releases.json", RELEASES);
  await page.reload(); // an idle page looks every 30 seconds; one that waits looks every 5
  await expect(page.getByText("The upgrade to v1.1.0 is waiting for the updater")).toBeVisible();
  await expect(page.getByTestId("release-v1.1.0").getByRole("button", { name: "Upgrade to v1.1.0" })).toBeDisabled();

  const attempt = { id: "a1", action: "upgrade", by: `the console, for ${ADMIN.email}`, from: "v1.0.0", to: "v1.1.0", step: "backup", result: "running", started: iso() };
  put("request.json", { id: "r1", action: "upgrade", version: "v1.1.0", by: ADMIN.email, state: "done", at: iso() });
  put("status.json", { ...IDLE, attempt });
  await expect(page.getByText("Step 4 of 7")).toBeVisible({ timeout: 20_000 });
  await expect(page.getByTestId("upgrade-banner")).toContainText("Backing up to v1.1.0");
  await expect(page.getByRole("button", { name: "Roll back…" })).toBeDisabled();

  put("status.json", { ...IDLE, running: "v1.1.0", previous: "v1.0.0", attempt: { ...attempt, step: "finished", result: "succeeded", ended: iso() } });
  await expect(page.getByText("Succeeded")).toBeVisible({ timeout: 20_000 });
  await expect(page.getByTestId("upgrade-banner")).toHaveCount(0);
});

test("a refused request shows its reason, and Roll back files a request", async () => {
  clear();
  put("status.json", IDLE);
  put("releases.json", RELEASES);
  put("request.json", { id: "r2", action: "upgrade", version: "v1.1.0", by: ADMIN.email, state: "refused", reason: "An upgrade began just now; the console asks for at most one an hour.", at: iso() });
  await page.goto("/settings?tab=deployment");
  await expect(page.getByText("The upgrade to v1.1.0 was not carried out")).toBeVisible();
  await expect(page.getByText(/at most one an hour/)).toBeVisible();

  await page.getByRole("button", { name: "Roll back…" }).click();
  const dialog = page.getByRole("dialog", { name: "Roll back EasyRMM" });
  await expect(dialog.getByText(/Everything recorded since is lost/)).toBeVisible();
  await dialog.getByRole("button", { name: "Roll back" }).click();
  await stepUp(page.getByText(/Rollback requested/));
  await expect(page.getByText(/Rollback requested/)).toBeVisible();
  expect(requests()).toEqual([{ id: expect.any(String), action: "rollback", by: ADMIN.email }]);
  const audit = (await (await page.request.get("/api/v1/audit?limit=20")).json()) as { items: { action: string }[] };
  expect(audit.items.map((i) => i.action)).toContain("updater.rollback_requested");
});

test("the server refuses what the page would not offer", async () => {
  clear();
  put("status.json", IDLE);
  put("releases.json", RELEASES);
  const csrf = ((await (await page.request.get("/api/v1/auth/session")).json()) as { csrfToken: string }).csrfToken;
  for (const [version, code] of [
    ["v1.2.0", "updater_unverified"],
    ["v1.0.0", "updater_not_newer"],
    ["v9.9.9", "updater_unknown_version"],
  ] as const) {
    const res = await page.request.post("/api/v1/updater/request", { data: { action: "upgrade", version }, headers: { "X-CSRF-Token": csrf } });
    expect(res.status(), version).toBe(409);
    expect(((await res.json()) as { error: { code: string } }).error.code).toBe(code);
  }
  expect(requests()).toEqual([]);
});
