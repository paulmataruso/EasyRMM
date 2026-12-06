// The warning about removed Windows devices whose remote access (EasyRMM's MeshAgent) may still be on the computer
// (ADR-0071), in the browser, against the server console.spec.ts leaves behind. The server marks a device when it is
// removed while its agent is off and it had a MeshAgent node; no MeshCentral runs in this suite, so the mark is put on
// the removed devices' rows in the database, which is the one thing here that is not the product's own doing.

import { execFileSync } from "node:child_process";
import { expect, test, type Page } from "@playwright/test";
import type { Agent } from "./agent";
import { nextCode } from "./authenticator";
import { enrollDevices } from "./enroll";

const ADMIN = { email: "alex@example.com", password: "harbor lantern quietly 42" };
const ADMIN_URL = process.env.EASYRMM_E2E_ADMIN_URL ?? "postgres://postgres:easyrmm-test-only@127.0.0.1:55432/postgres?sslmode=disable";
const DB = process.env.EASYRMM_E2E_DB ?? "easyrmm_e2e";
const NAMES = ["lb-win-one", "lb-win-two", "lb-win-three"];
const TITLE = "Remote access may still be installed on removed devices";

let admin: Page;
let csrf = "";
let devices: Agent[] = [];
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
  await admin.context().close();
});

/** Marks the removed devices as ones that may have left MeshAgent behind: what removing a device that had a MeshAgent node does. */
function markLeftBehind(ids: string[]) {
  const list = ids.map((id) => `'${id}'`).join(",");
  const url = ADMIN_URL.replace(/\/postgres\?/, `/${DB}?`);
  execFileSync("psql", [url, "-v", "ON_ERROR_STOP=1", "-q", "-c", `UPDATE retired_devices SET mesh_may_remain = true WHERE device_id IN (${list})`]);
}

/** Removes each device the way the console does when its agent is off: forced, without waiting for it. */
async function removeAll(page: Page, agents: Agent[]) {
  for (const d of agents) expect((await page.request.delete(`/api/v1/devices/${d.deviceId}`, { headers: { "X-CSRF-Token": csrf } })).status()).toBe(204);
  markLeftBehind(agents.map((d) => d.deviceId));
}

const bannerOf = (page: Page) => page.locator("div.rounded-md.border").filter({ has: page.getByText(TITLE, { exact: true }) });
const item = (page: Page, name: string) => bannerOf(page).getByRole("listitem").filter({ hasText: name });

test("removed Windows devices that may have left remote access behind are listed on the Devices page", async () => {
  const page = admin;
  devices = await enrollDevices(page, "Left behind", NAMES.map((hostname) => ({ hostname, platform: "windows" as const })), { poll: false });
  await removeAll(page, devices);

  await page.goto("/devices");
  await expect(bannerOf(page)).toBeVisible();
  for (const name of NAMES) await expect(item(page, name)).toBeVisible();
  await expect(bannerOf(page).getByRole("button", { name: "Remote access was removed from all" })).toBeVisible();
  await expect(bannerOf(page).getByRole("button", { name: "Dismiss all" })).toBeVisible();
  await expect(bannerOf(page).getByLabel("Removal script")).toContainText("EasyRMMMeshAgent");
});

test("'Remote access was removed' settles one device: it leaves the list for good, with an audit record", async () => {
  const page = admin;
  await bannerOf(page).getByRole("button", { name: `Remote access was removed from ${NAMES[0]}` }).click();
  await expect(item(page, NAMES[0]!)).toHaveCount(0);
  await expect(item(page, NAMES[1]!)).toBeVisible();

  await page.reload();
  await expect(item(page, NAMES[1]!)).toBeVisible();
  await expect(item(page, NAMES[0]!)).toHaveCount(0);
  const left = ((await (await page.request.get("/api/v1/removed-devices/left-behind")).json()) as { items: { id: string }[] }).items.map((d) => d.id);
  expect(left).toEqual(expect.arrayContaining([devices[1]!.deviceId, devices[2]!.deviceId]));
  expect(left).not.toContain(devices[0]!.deviceId);
  const audit = await (await page.request.get("/api/v1/audit?action=device.left_behind_settled")).text();
  expect(audit).toContain(NAMES[0]!);
});

test("'Dismiss' settles one device; with one left the all-devices buttons are gone, and the last one clears the warning", async () => {
  const page = admin;
  await bannerOf(page).getByRole("button", { name: `Dismiss the warning for ${NAMES[1]}` }).click();
  await expect(item(page, NAMES[1]!)).toHaveCount(0);
  await expect(item(page, NAMES[2]!)).toBeVisible();
  await expect(bannerOf(page).getByRole("button", { name: "Dismiss all" })).toHaveCount(0);
  await bannerOf(page).getByRole("button", { name: `Dismiss the warning for ${NAMES[2]}` }).click();
  await expect(bannerOf(page)).toHaveCount(0);
  const audit = await (await page.request.get("/api/v1/audit?action=device.left_behind_settled")).text();
  expect(audit).toContain(NAMES[1]!);
  expect(audit).toContain("dismissed");
});

test("'Remote access was removed from all' and 'Dismiss all' settle every listed device at once", async () => {
  const page = admin;
  const first = await enrollDevices(page, "Left behind again", ["lb-win-four", "lb-win-five"].map((hostname) => ({ hostname, platform: "windows" as const })), { poll: false });
  await removeAll(page, first);
  await page.goto("/devices");
  await expect(bannerOf(page).getByRole("listitem")).toHaveCount(2);
  await bannerOf(page).getByRole("button", { name: "Remote access was removed from all" }).click();
  await expect(bannerOf(page)).toHaveCount(0);
  await page.reload();
  await expect(page.getByRole("heading", { name: "Devices", exact: true, level: 1 })).toBeVisible();
  await expect(bannerOf(page)).toHaveCount(0);

  const second = await enrollDevices(page, "Left behind last", ["lb-win-six", "lb-win-seven"].map((hostname) => ({ hostname, platform: "windows" as const })), { poll: false });
  await removeAll(page, second);
  await page.goto("/devices");
  await expect(bannerOf(page).getByRole("listitem")).toHaveCount(2);
  await bannerOf(page).getByRole("button", { name: "Dismiss all" }).click();
  await expect(bannerOf(page)).toHaveCount(0);
});
