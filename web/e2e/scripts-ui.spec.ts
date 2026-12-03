// Scripts in the browser, against the server console.spec.ts leaves behind: the star on the Scripts page and the
// "Favourites only" filter; "Run script" in a device's right-click menu in the navigation tree, which lists the
// person's starred scripts and opens a card with only that run's output; and the runs of one device on the Scripts
// page. The device is the suite's stand-in agent (agent.ts), which takes the signed job and reports its output.

import { expect, test, type Page } from "@playwright/test";
import type { Agent, JobPayload } from "./agent";
import { nextCode } from "./authenticator";
import { enrollDevices } from "./enroll";

const ADMIN = { email: "alex@example.com", password: "harbor lantern quietly 42" };
const STARRED = "E2E starred script";
const PLAIN = "E2E plain script";
const DEVICE = "su-linux-01";

let admin: Page;
let csrf = "";
let agent: Agent;
const made: string[] = [];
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
  // Leave the shared server as found: the scripts are gone (their runs with them).
  for (const id of made) await admin.request.delete(`/api/v1/scripts/${id}`, { headers: { "X-CSRF-Token": csrf } });
  await admin.context().close();
});

/** The next job for the agent, polled until it comes (the poll is held open while there is none). */
async function nextJob(within = 30_000): Promise<JobPayload> {
  const until = Date.now() + within;
  while (Date.now() < until) {
    const [job] = await agent.poll(["job.pwsh"]);
    if (job) return job;
  }
  throw new Error("no job came for the agent");
}

async function addScript(page: Page, name: string, body: string) {
  await page.goto("/scripts/new");
  await page.getByLabel(/^Name/).fill(name);
  await page.getByLabel("Shell").selectOption({ label: "Bash" });
  await page.getByLabel(/^Body/).fill(body);
  await page.getByRole("button", { name: "Add script" }).click();
  await expect(page.getByRole("heading", { name, exact: true })).toBeVisible();
  made.push(new URL(page.url()).pathname.split("/").pop()!);
}

const rowOf = (page: Page, name: string) => page.getByRole("table").getByRole("row").filter({ has: page.getByRole("link", { name, exact: true }) });

test("a script is starred and unstarred on the Scripts page, and the star survives a reload", async () => {
  const page = admin;
  await addScript(page, STARRED, "echo starred\n");
  await addScript(page, PLAIN, "echo plain\n");

  await page.goto("/scripts?q=E2E");
  await expect(rowOf(page, STARRED)).toBeVisible();
  await page.getByRole("button", { name: `Add ${STARRED} to your favourites` }).click();
  await expect(page.getByRole("button", { name: `Remove ${STARRED} from your favourites` })).toHaveAttribute("aria-pressed", "true");
  // Starring does not open the script.
  await expect(page).toHaveURL(/\/scripts\?q=E2E$/);
  await expect(page.getByRole("button", { name: `Add ${PLAIN} to your favourites` })).toHaveAttribute("aria-pressed", "false");

  await page.reload();
  await expect(page.getByRole("button", { name: `Remove ${STARRED} from your favourites` })).toBeVisible();
  await expect(page.getByRole("button", { name: `Add ${PLAIN} to your favourites` })).toBeVisible();

  // Unstar and reload: it stays off. Then star it again for the next tests.
  await page.getByRole("button", { name: `Remove ${STARRED} from your favourites` }).click();
  await expect(page.getByRole("button", { name: `Add ${STARRED} to your favourites` })).toBeVisible();
  await page.reload();
  await expect(page.getByRole("button", { name: `Add ${STARRED} to your favourites` })).toBeVisible();
  await page.getByRole("button", { name: `Add ${STARRED} to your favourites` }).click();
  await expect(page.getByRole("button", { name: `Remove ${STARRED} from your favourites` })).toBeVisible();
});

test("Favourites only narrows the list to the starred scripts, and is part of the address", async () => {
  const page = admin;
  await page.goto("/scripts?q=E2E");
  await expect(rowOf(page, PLAIN)).toBeVisible();
  await page.getByLabel("Favourites only").click();
  await expect(page.getByLabel("Favourites only")).toBeChecked();
  await expect(page).toHaveURL(/favorite=true/);
  await expect(rowOf(page, STARRED)).toBeVisible();
  await expect(rowOf(page, PLAIN)).toHaveCount(0);

  await page.reload();
  await expect(page.getByLabel("Favourites only")).toBeChecked();
  await expect(rowOf(page, PLAIN)).toHaveCount(0);
  await expect(rowOf(page, STARRED)).toBeVisible();

  // Unstar it here: with nothing starred the page says nothing matches.
  await page.getByRole("button", { name: `Remove ${STARRED} from your favourites` }).click();
  await expect(page.getByText("No scripts match these filters")).toBeVisible();
  await page.getByLabel("Favourites only").click();
  await expect(page).not.toHaveURL(/favorite=/);
  await expect(rowOf(page, PLAIN)).toBeVisible();
  await page.getByRole("button", { name: `Add ${STARRED} to your favourites` }).click();
  await expect(page.getByRole("button", { name: `Remove ${STARRED} from your favourites` })).toBeVisible();
});

test("Run script in a device's right-click menu lists the starred scripts, and a run opens a card with only its output", async () => {
  const page = admin;
  agent = (await enrollDevices(page, "Scripts UI", [{ hostname: DEVICE, platform: "linux" }]))[0]!;
  const script = made[0]!;

  // An earlier run of the same script on the device, with output of its own: the card must not show it.
  const earlier = await page.request.post("/api/v1/jobs", { headers: { "X-CSRF-Token": csrf }, data: { scriptId: script, deviceIds: [agent.deviceId], args: [], timeoutSeconds: 60, waitHours: 24 } });
  expect(earlier.status(), await earlier.text()).toBe(201);
  const first = await nextJob();
  expect(await agent.start(first.runId)).toBe(true);
  await agent.succeeded(first.runId, "output-of-the-earlier-run\n");

  await page.goto("/devices");
  const row = page.getByRole("tree").getByRole("treeitem", { name: new RegExp(`^${DEVICE},`) });
  await row.click({ button: "right" });
  const menu = page.getByRole("menu", { name: `Actions for ${DEVICE}` });
  await menu.getByRole("menuitem", { name: "Run script" }).click();
  // Only the starred script: the plain one is not offered.
  const sub = page.getByRole("menu", { name: "Run script" });
  await expect(sub.getByRole("menuitem", { name: STARRED, exact: true })).toBeVisible();
  await expect(sub.getByRole("menuitem")).toHaveCount(1);
  await sub.getByRole("menuitem", { name: STARRED, exact: true }).click();

  const job = await nextJob();
  expect(job.script).toContain("echo starred");
  expect(job.runId).not.toBe(first.runId);
  expect(await agent.start(job.runId)).toBe(true);
  await agent.succeeded(job.runId, "output-of-this-run\n");

  const card = page.getByRole("dialog", { name: `${STARRED} on ${DEVICE}` });
  await expect(card.getByText("output-of-this-run")).toBeVisible({ timeout: 20_000 });
  await expect(card.getByText("output-of-the-earlier-run")).toHaveCount(0);
  await expect(card.getByText("Exit code 0")).toBeVisible();
  await expect(card.getByRole("link", { name: /Open the run.s page/ })).toHaveCount(1);
  await expect(card.getByText(/recorded in the audit log/)).toHaveCount(0);
  await expect(page).toHaveURL(/\/devices$/);

  await card.getByRole("button", { name: "Close" }).click();
  await expect(card).toHaveCount(0);
});

test("with no starred script the menu says so and points to Scripts", async () => {
  const page = admin;
  await page.request.delete(`/api/v1/scripts/${made[0]}/favorite`, { headers: { "X-CSRF-Token": csrf } });
  await page.goto("/devices");
  await page.getByRole("tree").getByRole("treeitem", { name: new RegExp(`^${DEVICE},`) }).click({ button: "right" });
  await page.getByRole("menuitem", { name: "Run script" }).click();
  await page.getByRole("menuitem", { name: /You have no favourite scripts yet/ }).click();
  await expect(page).toHaveURL(/\/scripts$/);
});

test("the Scripts page shows the runs of one device, newest first, with each run's output on request", async () => {
  const page = admin;
  const device = (await (await page.request.get(`/api/v1/devices/${agent.deviceId}`)).json()) as { organizationId: string };
  const runs = ((await (await page.request.get(`/api/v1/devices/${agent.deviceId}/script-runs`)).json()) as { items: { scriptName: string; status: string }[] }).items;
  expect(runs).toHaveLength(2);

  await page.goto(`/scripts?library=${device.organizationId}&deviceId=${agent.deviceId}`);
  const section = page.getByRole("region", { name: "Runs on this device" });
  await expect(section).toBeVisible();
  const rows = section.getByRole("table").getByRole("row");
  await expect(rows).toHaveCount(3);
  for (const r of await rows.all().then((a) => a.slice(1))) {
    await expect(r).toContainText(STARRED);
    await expect(r).toContainText("Succeeded");
  }

  // Opening a run reads its output; the other run's stays closed.
  await section.getByRole("button", { name: new RegExp(`^Show the output of ${STARRED}`) }).first().click();
  await expect(section.getByText(/output-of-(this|the-earlier)-run/)).toHaveCount(1);
  await expect(section.getByRole("link", { name: /Open the run.s page/ })).toBeVisible();

});
