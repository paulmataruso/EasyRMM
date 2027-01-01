// ADR-0143 slice L4, in the browser, against the server console.spec.ts leaves behind (it sorts first): Patching at a
// site asks for that site's jobs, alerts and counts, opens a device without leaving the section, and links to the
// site's patching settings. The organization, site and linked device are the ones that story creates.

import { expect, test, type Page } from "@playwright/test";
import { nextCode } from "./authenticator";

const ADMIN = { email: "alex@example.com", password: "harbor lantern quietly 42" };

let admin: Page;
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

const tree = () => admin.getByRole("tree", { name: "Patching: organizations, sites, groups and devices" });

test("a site's jobs and alerts are asked for that site, and its settings are one link away", async () => {
  const page = admin;
  await page.goto("/patching");
  await tree().getByRole("treeitem", { name: /^Downtown clinic/ }).click();
  await expect(page).toHaveURL(/siteId=/);
  const site = new URL(page.url()).searchParams.get("siteId") ?? "";

  const jobs = page.waitForResponse((r) => r.url().includes("/api/v1/patching/jobs?") && r.url().includes(`siteId=${site}`));
  await page.getByRole("tab", { name: "Jobs" }).click();
  expect((await jobs).status()).toBe(200);

  const alerts = page.waitForResponse((r) => r.url().includes("/api/v1/patching/alerts?") && r.url().includes(`siteId=${site}`));
  await page.getByRole("tab", { name: "Alerts" }).click();
  expect((await alerts).status()).toBe(200);
  await expect(page.getByText("Alerts of the devices in this site.", { exact: false })).toBeVisible();

  await page.getByRole("link", { name: "Patching settings" }).click();
  await expect(page).toHaveURL(new RegExp(`/sites/${site}\\?tab=patching$`));
});

test("a device on the Devices tab opens inside Patching", async () => {
  const page = admin;
  await page.goto("/patching?tab=devices");
  await page.getByRole("main").getByRole("table").getByRole("link").first().click();
  await expect(page).toHaveURL(/\/patching\/devices\/[^/?]+$/);
  await expect(tree()).toBeVisible();
});
