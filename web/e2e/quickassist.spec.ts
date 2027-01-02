// ADR-0080: Quick Assist, in the browser, against the real server and the real agent. The console makes a one-time
// link; the program the link serves is the real agent, run here as the user would run it: it asks, and only once the
// user allows does it show a code (ADR-0145); the technician accepts in the console by typing the code, the computer
// is listed as active, and ending the session
// from the console makes the program remove its folder and report that it did. Runs after console.spec.ts, which
// leaves the signed-in administrator behind.

import { spawn } from "node:child_process";
import { existsSync, mkdtempSync, readdirSync, writeFileSync, chmodSync } from "node:fs";
import { hostname, tmpdir } from "node:os";
import { join } from "node:path";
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

test("a link, the real program, acceptance by the code, the active list, and a verified clean-up", async () => {
  test.setTimeout(120_000);
  const page = admin;
  // The Request page: one click on New link makes a link, with no name asked for, and shows it with its expiry.
  await page.goto("/quickassist");
  await expect(page.getByRole("button", { name: "New permanent link" })).toHaveCount(0);
  // A link is made for an organization; with more than one, Quick Assist starts at "All organizations" and New link
  // is disabled until one is chosen (ADR-0143 M11). Choose the first.
  await page.getByRole("combobox", { name: "Organization" }).selectOption({ index: 1 });
  await page.getByRole("button", { name: "New link" }).click();
  await expect(page.getByText(/Works once, until/)).toBeVisible();
  await expect(page.getByRole("button", { name: /Copy/ })).toBeVisible();
  const link = await page.getByRole("textbox", { name: "Link", exact: true }).inputValue();
  await page.getByRole("button", { name: "Done" }).click();

  // The user opens the page, and downloads the program.
  const shown = await page.request.get(link);
  expect(shown.status()).toBe(200);
  expect(await shown.text()).toContain("Support link, ");
  const file = await page.request.get(`${link}/download?os=linux`);
  expect(file.status()).toBe(200);
  const dir = mkdtempSync(join(tmpdir(), "qa-e2e-"));
  const exe = join(dir, "easyrmm-quick-assist");
  writeFileSync(exe, await file.body());
  chmodSync(exe, 0o700);
  // A one-time link serves once.
  expect((await page.request.get(`${link}/download?os=linux`)).status()).toBe(404);

  const proc = spawn(exe, ["quick-assist", "--server", new URL(page.url()).origin, "--base-dir", dir, "--poll", "300ms"], { stdio: ["pipe", "pipe", "inherit"] });
  let out = "";
  proc.stdout.on("data", (b: Buffer) => (out += b.toString()));
  const exited = new Promise<number | null>((r) => proc.on("exit", (c) => r(c)));
  // The code is shown only after the user allows (ADR-0145: the mode is not known
  // until after consent), so wait for the consent screen, allow, then read the code.
  await expect.poll(() => /EasyRMM remote support/.test(out), { timeout: 30_000 }).toBe(true);
  proc.stdin.write("YES\n");
  await expect.poll(() => /Your session code: (\d{6})/.test(out), { timeout: 30_000 }).toBe(true);
  const code = /Your session code: (\d{6})/.exec(out)?.[1] ?? "";

  // The technician sees the request, and the code is nowhere on the page.
  await page.goto("/quickassist");
  const row = page.getByRole("row").filter({ hasText: "Support link, " });
  await expect(row).toBeVisible({ timeout: 30_000 });
  await expect(page.locator("body")).not.toContainText(code);
  await row.getByRole("button", { name: /Accept/ }).click();
  const accept = page.getByRole("dialog");
  await accept.getByLabel("Code from the user's screen").fill("000000");
  await accept.getByRole("button", { name: "Accept" }).click();
  await expect(accept.getByText(/Tries left: 2/)).toBeVisible();
  await accept.getByLabel("Code from the user's screen").fill(code);
  await accept.getByRole("button", { name: "Accept" }).click();

  await page.goto("/quickassist?view=active");
  const active = page.getByRole("row").filter({ hasText: "Support link, " });
  await expect(active).toBeVisible({ timeout: 30_000 });
  await expect.poll(() => /accepted/.test(out), { timeout: 30_000 }).toBe(true);
  // The computer is not in the ordinary Devices list.
  await page.goto("/devices");
  await expect(page.getByRole("link", { name: new RegExp(hostname()) })).toHaveCount(0);

  await page.goto("/quickassist?view=active");
  await page.getByRole("button", { name: "End session" }).click();
  expect(await exited).toBe(0);
  expect(readdirSync(dir).filter((n) => n.startsWith("easyrmm-qa-"))).toEqual([]);
  expect(existsSync(exe)).toBe(true); // the user's download is theirs to delete

  await page.goto("/quickassist?view=ended");
  await expect(page.getByText(/Ended by the technician\. Cleaned up, verified\./)).toBeVisible({ timeout: 30_000 });
});
