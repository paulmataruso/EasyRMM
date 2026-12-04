// Tab completion in the script editor, in the browser: Tab completes a word, indents when there is nothing to complete,
// Shift+Tab outdents, Escape then Tab leaves the editor, and python3 and sh have lists of their own. Nothing is saved.

import { expect, test, type Page } from "@playwright/test";
import { readFileSync } from "node:fs";
import { enrollAuthenticator, nextCode } from "./authenticator";

const ADMIN = { email: "alex@example.com", password: "harbor lantern quietly 42" };

let page: Page;
test.describe.configure({ mode: "serial" });
// Self-contained: on a server nobody has set up yet this creates the administrator; where console.spec.ts already did,
// it signs in as that administrator.
test.beforeAll(async ({ browser }) => {
  page = await (await browser.newContext()).newPage();
  // The dashboard, so that signing in comes back to "/" (another page would be a returnTo).
  await page.goto("/");
  await page.waitForURL(/\/(setup|login)$/);
  if (/\/setup$/.test(page.url())) {
    const token = readFileSync(new URL("./.run/data/setup-token", import.meta.url), "utf8").trim();
    await page.getByLabel(/^Setup token/).fill(token);
    await page.getByLabel(/^First organization/).fill("Completion Test");
    await page.getByLabel(/^Your name/).fill("Alex Rivera");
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
    return;
  }
  await page.getByLabel(/^Email/).fill(ADMIN.email);
  await page.getByLabel(/^Password/).fill(ADMIN.password);
  await page.getByRole("button", { name: "Sign in" }).click();
  await page.getByLabel(/^Verification code/).fill(await nextCode(page, ADMIN.email));
  await page.getByRole("button", { name: "Verify" }).click();
  await expect(page).toHaveURL(/\/$/);
});
test.afterAll(async () => {
  await page.context().close();
});

const body = () => page.getByLabel(/^Body/);

async function newScript(shell: string) {
  await page.goto("/scripts/new");
  await page.getByLabel("Shell").selectOption({ label: shell });
  await body().click();
}

test("Tab completes a Python module, then indents and outdents, and Escape then Tab leaves the editor", async () => {
  await newScript("Python 3");
  await body().pressSequentially("import subproc");
  await body().press("Escape");
  await body().press("ArrowRight");
  await body().press("Tab");
  await expect(body()).toHaveValue("import subprocess");

  await body().press("Enter");
  await body().press("Tab");
  await body().pressSequentially("x");
  await expect(body()).toHaveValue("import subprocess\n    x");
  await body().press("Shift+Tab");
  await expect(body()).toHaveValue("import subprocess\nx");

  await body().press("Escape");
  await body().press("Tab");
  await expect(body()).not.toBeFocused();
});

test("Python completes the members of a module, and sh offers no bash-only variable", async () => {
  await newScript("Python 3");
  await body().pressSequentially("os.path.jo");
  await expect(page.getByRole("option", { name: /os\.path\.join/ })).toBeVisible();
  await body().press("Tab");
  await expect(body()).toHaveValue("os.path.join");

  await newScript("POSIX sh");
  await body().pressSequentially("echo $BASH_VER");
  await expect(page.getByRole("listbox")).toHaveCount(0);
  await body().pressSequentially(" $EASYRMM_R");
  await expect(page.getByRole("option", { name: /EASYRMM_RUN_ID/ })).toBeVisible();
  await expect(page.getByText(/Escape and then Tab to leave the editor/)).toBeVisible();
});
