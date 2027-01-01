// ADR-0143 slice L2, in the browser, against the server console.spec.ts leaves behind (it sorts first): the settings
// that moved onto their level. The Software and Maintenance windows tabs of an organization and a site, the old Software
// policies address, the organization's own log retention on its Logs tab, and the session wallpaper named on Remote
// access. The organization and site are the ones that story creates.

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

test("the old Software policies address goes to the level's Software tab, and never picks an organization", async () => {
  const page = admin;
  await page.goto("/software?tab=policies");
  await expect(page).toHaveURL(/\/organizations$/);
  await page.getByRole("link", { name: "Contoso Dental Group" }).first().click();
  const id = page.url().split("/").pop() ?? "";
  await page.goto(`/software?tab=policies&organizationId=${id}`);
  await expect(page).toHaveURL(new RegExp(`/organizations/${id}\\?tab=software$`));
  await expect(page.getByRole("tab", { name: "Software" })).toHaveAttribute("aria-selected", "true");
  await expect(page.getByRole("heading", { name: "Installs on check-in" })).toBeVisible();
  await page.goto("/software");
  await expect(page.getByRole("tab", { name: "Policies" })).toHaveCount(0);
});

test("a maintenance window is added on the site's tab, shown on the organization's, and deleted", async () => {
  const page = admin;
  await page.goto("/organizations");
  await page.getByRole("link", { name: "Contoso Dental Group" }).first().click();
  const organization = page.url();
  await page.getByRole("link", { name: "Downtown clinic" }).first().click();
  await page.getByRole("tab", { name: "Maintenance windows" }).click();
  await page.getByRole("button", { name: "Add window" }).click();
  const dialog = page.getByRole("dialog");
  await dialog.getByLabel(/^Name/).fill("E2E level window");
  await dialog.getByRole("button", { name: "Add window" }).click();
  await expect(page.getByRole("cell", { name: /E2E level window/ })).toBeVisible();

  await page.goto(`${organization}?tab=maintenance-windows`);
  const row = page.getByRole("row", { name: /E2E level window/ });
  await expect(row).toContainText("Downtown clinic");
  await row.getByRole("button", { name: "Delete" }).click();
  await page.getByRole("dialog").getByRole("button", { name: "Delete window" }).click();
  await expect(page.getByRole("row", { name: /E2E level window/ })).toHaveCount(0);

  await page.getByRole("tab", { name: "Notifications" }).click();
  await expect(page.getByRole("button", { name: "Add window" })).toHaveCount(0);
});

test("the organization's log retention is set on its Logs tab, and its wallpaper is named on Remote access", async () => {
  const page = admin;
  await page.goto("/organizations");
  await page.getByRole("link", { name: "Contoso Dental Group" }).first().click();
  await page.getByRole("tab", { name: "Logs" }).click();
  const keep = page.getByLabel(/^Keep logs for/);
  await keep.selectOption("60");
  await page.getByRole("button", { name: "Save" }).click();
  await expect(page.getByText("In effect: 60 days", { exact: false })).toBeVisible();
  // Put it back to the platform's.
  await keep.selectOption("");
  await page.getByRole("button", { name: "Save" }).click();
  await expect(page.getByText("In effect: 30 days", { exact: false })).toBeVisible();

  await page.getByRole("tab", { name: "Remote access" }).click();
  await page.getByRole("link", { name: /Change it in Settings/ }).click();
  await expect(page).toHaveURL(/\/settings\?tab=session-wallpaper$/);
});
