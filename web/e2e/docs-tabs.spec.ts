// ADR-0066, in the browser, against the server console.spec.ts leaves behind: a site's Documentation, Credentials
// (password manager references) and Files tabs, their dialogs, and the confirmation that lists what a site holds
// before it is deleted. Credentials themselves need the keystore, which this server does not run, so the site's
// credential count is covered by the integration tests; here the count is of a page, a reference and a file.

import { expect, test, type Page } from "@playwright/test";
import { nextCode } from "./authenticator";

const ADMIN = {
  email: "alex@example.com",
  password: "harbor lantern quietly 42",
};
const SITE = "Records site";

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

test("a new site gets a page, a reference and a file, each from its own tab", async () => {
  const page = admin;
  await page.goto("/organizations");
  await page.getByRole("main").getByRole("link", { name: "Contoso Dental Group" }).click();
  await page.getByRole("button", { name: "Add site" }).click();
  const form = page.getByRole("dialog", { name: "New site" });
  await form.getByLabel(/^Name/).fill(SITE);
  await form.getByLabel(/^Time zone/).fill("America/New_York");
  await form.getByRole("button", { name: "Create site" }).click();
  await expect(page.getByRole("heading", { name: SITE })).toBeVisible();

  // Documentation: a page, listed under its section.
  await page.getByRole("tab", { name: "Documentation" }).click();
  await expect(page).toHaveURL(/\?tab=documentation$/);
  await page.getByRole("button", { name: "New page" }).click();
  await page.getByLabel("Title").fill("Router notes");
  await page.getByRole("textbox", { name: "Section" }).fill("Network");
  await page.getByLabel("Text").fill("The router sits in the comms room.");
  await page.getByRole("button", { name: "Save", exact: true }).click();
  await expect(page.getByRole("heading", { name: "Router notes" })).toBeVisible();

  // Credentials: a password manager reference, whose dialog keeps the secret out.
  await page.getByRole("tab", { name: "Credentials" }).click();
  await page.getByRole("button", { name: "Add a reference" }).click();
  const reference = page.getByRole("dialog", { name: "New password manager reference" });
  await expect(reference.getByText("Never put the secret here.")).toBeVisible();
  await reference.getByLabel(/^Name/).fill("Router admin");
  await reference.getByLabel("Item name").fill("Router admin login");
  await reference.getByRole("button", { name: "Add reference" }).click();
  await expect(reference).toBeHidden();
  await expect(page.getByText("Router admin", { exact: true })).toBeVisible();

  // Files: one small file, which the list shows.
  await page.getByRole("tab", { name: "Files" }).click();
  await page.getByLabel("Choose a file to upload").setInputFiles({ name: "wiring.txt", mimeType: "text/plain", buffer: Buffer.from("rack 1, port 12") });
  await expect(page.getByRole("list", { name: "Files" }).getByText("wiring.txt")).toBeVisible();
});

test("deleting the site lists what it holds, and goes through only once that is confirmed", async () => {
  const page = admin;
  await page.getByRole("button", { name: "Delete", exact: true }).click();
  const confirm = page.getByRole("dialog", { name: "Delete site" });
  await confirm.getByLabel(/Type .* to confirm/).fill(SITE);
  await confirm.getByRole("button", { name: "Delete site" }).click();
  await expect(confirm.getByText(/holds 1 page/)).toBeVisible();
  await expect(confirm.getByText(/1 reference/)).toBeVisible();
  await expect(confirm.getByText(/1 attachment/)).toBeVisible();
  await confirm.getByRole("button", { name: "Delete site and its documentation" }).click();
  await expect(page.getByRole("heading", { name: "Contoso Dental Group" })).toBeVisible();
  await expect(page.getByRole("main").getByRole("link", { name: SITE })).toHaveCount(0);
});
