// A script run on a whole site from the navigation tree (ADR-0064, Targets), against the server console.spec.ts leaves
// behind: right-click the site, "Run script…", choose a script, see what the site resolves to and each device, type the
// number, and the agent (agent.ts) gets the signed job.

import { expect, test, type Page } from "@playwright/test";
import type { Agent, JobPayload } from "./agent";
import { nextCode } from "./authenticator";
import { enrollDevices } from "./enroll";

const ADMIN = { email: "alex@example.com", password: "harbor lantern quietly 42" };
const SCRIPT = "E2E site-wide script";
const DEVICE = "tg-linux-01";

let admin: Page;
let csrf = "";
let agent: Agent;
let scriptId = "";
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
  if (scriptId) await admin.request.delete(`/api/v1/scripts/${scriptId}`, { headers: { "X-CSRF-Token": csrf } });
  await admin.context().close();
});

async function nextJob(within = 30_000): Promise<JobPayload> {
  const until = Date.now() + within;
  while (Date.now() < until) {
    const [job] = await agent.poll(["job.pwsh"]);
    if (job) return job;
  }
  throw new Error("no job came for the agent");
}

test("Run script on a site: the counts, each device, the number typed, and the job reaches the device", async () => {
  const page = admin;
  agent = (await enrollDevices(page, "Targets UI", [{ hostname: DEVICE, platform: "linux" }]))[0]!;
  await page.goto("/scripts/new");
  await page.getByLabel(/^Name/).fill(SCRIPT);
  await page.getByLabel("Shell").selectOption({ label: "Bash" });
  await page.getByLabel(/^Body/).fill("echo site-wide\n");
  await page.getByRole("button", { name: "Add script" }).click();
  await expect(page.getByRole("heading", { name: SCRIPT, exact: true })).toBeVisible();
  scriptId = new URL(page.url()).pathname.split("/").pop()!;

  await page.goto("/devices");
  await page.getByRole("tree").getByRole("treeitem", { name: /^Downtown clinic/ }).click({ button: "right" });
  await page.getByRole("menu", { name: "Actions for Downtown clinic" }).getByRole("menuitem", { name: "Run script…" }).click();
  const dialog = page.getByRole("dialog", { name: "Run a script" });
  await dialog.getByLabel(/^Script/).selectOption({ label: SCRIPT });

  // What the site resolves to, and the device list that tells which will run it.
  await expect(dialog.getByText(/^\d+ devices? in Site Downtown clinic/)).toBeVisible();
  await dialog.getByText(/^Devices one by one/).click();
  const row = dialog.getByRole("list", { name: "Devices in the selection" }).getByRole("listitem").filter({ hasText: DEVICE });
  await expect(row).toContainText("Will run it");

  // Run is refused until the number that will run it is typed.
  const willRun = Number(/\((\d+) will run it/.exec(await dialog.getByText(/^Devices one by one/).innerText())?.[1]);
  expect(willRun).toBeGreaterThan(0);
  await dialog.getByLabel(new RegExp(`^Type ${willRun}, the number of devices`)).fill(String(willRun + 1));
  await dialog.getByRole("button", { name: `Run on ${willRun} device${willRun === 1 ? "" : "s"}` }).click();
  await expect(dialog.getByText(`Type ${willRun}, the number of devices that will run it.`)).toBeVisible();
  await dialog.getByLabel(new RegExp(`^Type ${willRun}, the number of devices`)).fill(String(willRun));
  await dialog.getByRole("button", { name: `Run on ${willRun} device${willRun === 1 ? "" : "s"}` }).click();

  await expect(page).toHaveURL(/\/jobs\//);
  const job = await nextJob();
  expect(job.script).toContain("echo site-wide");
});
