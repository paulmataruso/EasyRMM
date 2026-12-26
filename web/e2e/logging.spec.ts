// The Logging module (ADR-0060 amendment), in the browser against the server console.spec.ts leaves behind: the main
// navigation has Logging, its views open from the tabs and keep their filters in the address, and the live view opens
// its event stream. The stack has no computers sending logs, so the views are shown empty (or, where the log store is
// not configured, with its message); what is checked is that each view exists and works, not what it counts.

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

test("Logging is in the main navigation and opens on its overview, with a view for each question", async () => {
  const page = admin;
  await page.getByRole("navigation", { name: "Main" }).getByRole("link", { name: "Logging" }).click();
  await expect(page).toHaveURL(/\/logs/);
  await expect(page.getByRole("heading", { name: "Logging", level: 1 })).toBeVisible();
  for (const name of ["Overview", "Search", "Live", "Applications", "Computers"]) {
    await expect(page.getByRole("tab", { name })).toBeVisible();
  }
  await expect(page.getByRole("tab", { name: "Overview" })).toHaveAttribute("aria-selected", "true");
});

test("Search keeps its filters in the address and the other views read them", async () => {
  const page = admin;
  await page.getByRole("tab", { name: "Search" }).click();
  await expect(page).toHaveURL(/view=search/);
  await page.getByLabel("Operating system").selectOption("linux");
  await page.getByLabel("Text").fill("timed out");
  await page.getByRole("button", { name: "Search", exact: true }).click();
  await expect(page).toHaveURL(/os=linux/);
  await page.getByRole("tab", { name: "Applications" }).click();
  await expect(page).toHaveURL(/view=apps/);
  await expect(page).toHaveURL(/os=linux/);
  await expect(page.getByLabel("Operating system")).toHaveValue("linux");
});

test("Live opens the event stream with the filters, and says what it is waiting for", async () => {
  const page = admin;
  const stream = page.waitForRequest((r) => r.url().includes("/api/v1/logs/stream"));
  await page.getByRole("tab", { name: "Live" }).click();
  const req = await stream;
  expect(new URL(req.url()).searchParams.get("os")).toBe("linux");
  await expect(page.getByRole("button", { name: "Pause" })).toBeVisible();
  // Either connected and waiting, or told why not (a stack without a log store): never blank.
  await expect(page.getByText(/Waiting for events|could not connect/).first()).toBeVisible();
  await page.getByRole("button", { name: "Pause" }).click();
  await expect(page.getByRole("button", { name: /Resume/ })).toBeVisible();
});
