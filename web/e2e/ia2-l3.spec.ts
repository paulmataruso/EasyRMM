// ADR-0143 slice L3, in the browser, against the server console.spec.ts leaves behind (it sorts first): the work
// sections follow the Organizations tree and narrow in place, Quick Assist starts at all organizations, and each list
// says what it shows. The organizations and site are the ones that story creates.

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

for (const [section, path] of [
  ["Scheduled", "/scheduled"],
  ["Automations", "/automations"],
  ["Software", "/software"],
] as const) {
  test(`${section} narrows in place from the Organizations tree and says what it shows`, async () => {
    const page = admin;
    await page.goto(path);
    const tree = page.getByRole("tree", { name: `${section}: organizations, sites, groups and devices` });
    await tree.getByRole("treeitem", { name: /^Contoso Dental Group/ }).click();
    await expect(page).toHaveURL(new RegExp(`${path}\\?organizationId=[^&]+$`));
    await tree.getByRole("treeitem", { name: /^Downtown clinic/ }).click();
    await expect(page).toHaveURL(new RegExp(`${path}\\?organizationId=[^&]+&siteId=[^&]+$`));
    await expect(page.getByTestId("scope-note")).toContainText(/Downtown clinic|Contoso Dental Group/);
    await page.getByRole("button", { name: new RegExp(`^All ${section === "Scheduled" ? "scheduled tasks" : section.toLowerCase()}`) }).click();
    await expect(page).toHaveURL(new RegExp(`${path}$`));
    await expect(page.getByTestId("scope-note")).toHaveCount(0);
  });
}

test("Quick Assist starts at all organizations", async () => {
  const page = admin;
  await page.goto("/quickassist");
  await expect(page.getByRole("combobox", { name: "Organization" })).toHaveValue("");
  await expect(page.getByTestId("scope-note")).toContainText("Showing every organization");
});
