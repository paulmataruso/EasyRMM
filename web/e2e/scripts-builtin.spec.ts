// ADR-0094 in the browser, against the server console.spec.ts leaves behind: the script library the server wrote when
// it started is on the Scripts page, marked Built-in and filtered through the page's address; a built-in script's page
// offers no way to change it, and the server refuses one that is asked for anyway; Duplicate opens the new-script form
// filled in, and what it adds is an ordinary script of one's own. The story reads the first built-in script the page
// lists and never names one: which scripts the library holds is not this suite's business.

import { expect, test, type Page } from "@playwright/test";
import { nextCode } from "./authenticator";

const ADMIN = { email: "alex@example.com", password: "harbor lantern quietly 42" };

let admin: Page;
let csrf = "";
let copyId = "";
let taskId = "";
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
  // Leave the shared server as found: the copy is gone, and the task runs nothing.
  if (copyId) await admin.request.delete(`/api/v1/scripts/${copyId}`, { headers: { "X-CSRF-Token": csrf } });
  if (taskId) await admin.request.post(`/api/v1/scheduled-tasks/${taskId}/cancel`, { headers: { "X-CSRF-Token": csrf } });
  await admin.context().close();
});

/** The Scripts page lists exactly n scripts: a table of n rows under its heading, or the page's word that nothing matches. */
async function expectListed(page: Page, n: number) {
  if (n === 0) await expect(page.getByText("No scripts match these filters")).toBeVisible();
  else await expect(page.getByRole("table").getByRole("row")).toHaveCount(n + 1);
}

test("the built-in scripts are listed with a badge, and the filters are part of the address", async () => {
  const page = admin;
  // What the server has, to hold the page to: the built-in scripts, and which of them are for Windows.
  const all = ((await (await page.request.get("/api/v1/scripts?source=builtin")).json()) as { items: { builtin: boolean; category: string; shell: string }[] }).items;
  expect(all.length).toBeGreaterThan(0);
  expect(all.every((s) => s.builtin && s.category !== "")).toBe(true);
  const windows = all.filter((s) => ["powershell", "pwsh", "cmd"].includes(s.shell)).length;

  await page.goto("/scripts");
  await page.getByLabel("Source").selectOption({ label: "Built-in" });
  await expect(page).toHaveURL(/\/scripts\?source=builtin$/);
  await expectListed(page, all.length);
  // Every row is a built-in script and says so.
  await expect(page.getByRole("table").getByText("Built-in", { exact: true })).toHaveCount(all.length);

  // One platform at a time, from each script's shell.
  await page.getByLabel("Platform").selectOption({ label: "Windows" });
  await expect(page).toHaveURL(/source=builtin&platform=windows$/);
  await expectListed(page, windows);
  await page.getByLabel("Platform").selectOption({ label: "Linux" });
  await expect(page).toHaveURL(/source=builtin&platform=linux$/);
  await expectListed(page, all.length - windows);

  // One category, chosen from the list the server gives. Each change is on the page before the next is made, as it
  // is for a person.
  const category = all[0]!.category;
  await page.getByLabel("Platform").selectOption({ label: "All" });
  await expect(page).toHaveURL(/\/scripts\?source=builtin$/);
  await expectListed(page, all.length);
  await page.getByLabel("Category").selectOption({ label: category });
  await expect(page).toHaveURL(/source=builtin&category=[^&]+$/);
  await expectListed(page, all.filter((s) => s.category === category).length);

  // The filtered library opens from its address, and "Yours" has no built-in script in it.
  await page.goto("/scripts?source=custom");
  await expect(page.getByLabel("Source")).toHaveValue("custom");
  await expect(page.getByRole("table").or(page.getByText("No scripts match these filters"))).toBeVisible();
  await expect(page.getByRole("table").getByText("Built-in", { exact: true })).toHaveCount(0);
});

test("each built-in script's row shows its category and badge, and the list offers nothing to change it", async () => {
  const page = admin;
  const all = ((await (await page.request.get("/api/v1/scripts?source=builtin")).json()) as { items: { name: string; category: string }[] }).items;
  await page.goto("/scripts?source=builtin");
  const first = all[0]!;
  const row = page.getByRole("table").getByRole("row").nth(1);
  await expect(row.getByRole("link")).toHaveText(first.name);
  await expect(row.getByRole("cell", { name: first.category, exact: true })).toBeVisible();
  await expect(row.getByText("Built-in", { exact: true })).toBeVisible();
  await expect(page.getByRole("table").getByRole("button", { name: /^(Edit|Delete)/ })).toHaveCount(0);
  await expect(page.getByRole("table").getByRole("link", { name: /^(Edit|Delete)/ })).toHaveCount(0);
});

test("a built-in script cannot be changed, and Duplicate makes a script of one's own from it", async () => {
  const page = admin;
  await page.goto("/scripts?source=builtin");
  const first = page.getByRole("table").getByRole("row").nth(1).getByRole("link");
  const name = (await first.innerText()).trim();
  await first.click();

  await expect(page.getByRole("heading", { name, exact: true })).toBeVisible();
  await expect(page.getByText("This is a built-in script")).toBeVisible();
  await expect(page.getByRole("link", { name: "Edit", exact: true })).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Delete", exact: true })).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Run", exact: true })).toBeVisible();
  await expect(page.getByRole("heading", { name: "Description" })).toBeVisible();

  // The server refuses the change and the deletion a page does not offer.
  const id = new URL(page.url()).pathname.split("/").pop()!;
  const headers = { "X-CSRF-Token": csrf };
  const patched = await page.request.patch(`/api/v1/scripts/${id}`, { headers, data: { body: "exit 1" } });
  expect(patched.status()).toBe(409);
  expect(((await patched.json()) as { error: { code: string } }).error.code).toBe("builtin_script");
  expect((await page.request.delete(`/api/v1/scripts/${id}`, { headers })).status()).toBe(409);

  // Its star works like any other script's.
  await page.getByRole("button", { name: `Add ${name} to your favourites` }).click();
  await expect(page.getByRole("button", { name: `Remove ${name} from your favourites` })).toBeVisible();
  await page.getByRole("button", { name: `Remove ${name} from your favourites` }).click();
  await expect(page.getByRole("button", { name: `Add ${name} to your favourites` })).toBeVisible();

  // Duplicate: the new-script form, filled in.
  const body = await page.request.get(`/api/v1/scripts/${id}`);
  const original = (await body.json()) as { body: string; category: string; shell: string };
  await page.getByRole("link", { name: "Duplicate" }).click();
  await expect(page).toHaveURL(new RegExp(`/scripts/new\\?from=${id}$`));
  await expect(page.getByRole("heading", { name: "New script" })).toBeVisible();
  await expect(page.getByLabel(/^Name/)).toHaveValue(`Copy of ${name}`);
  await expect(page.getByLabel("Category")).toHaveValue(original.category);
  await expect(page.getByLabel("Shell")).toHaveValue(original.shell);
  await expect(page.getByLabel(/^Body/)).toHaveValue(original.body);
  await page.getByRole("button", { name: "Add script" }).click();

  // The copy is an ordinary script: it can be edited and deleted, and it is not built in.
  await expect(page.getByRole("heading", { name: `Copy of ${name}`, exact: true })).toBeVisible();
  copyId = new URL(page.url()).pathname.split("/").pop()!;
  expect(copyId).not.toBe(id);
  await expect(page.getByText("This is a built-in script")).toHaveCount(0);
  await expect(page.getByRole("link", { name: "Edit", exact: true })).toBeVisible();
  await expect(page.getByRole("button", { name: "Delete", exact: true })).toBeVisible();
  const copy = (await (await page.request.get(`/api/v1/scripts/${copyId}`)).json()) as { builtin: boolean; body: string; category: string };
  expect(copy).toMatchObject({ builtin: false, body: original.body, category: original.category });

  // The copy is listed under "Yours" and not under "Built-in"; the original is the other way round.
  await page.goto(`/scripts?q=${encodeURIComponent(`Copy of ${name}`)}&source=custom`);
  await expect(page.getByRole("table").getByRole("link", { name: `Copy of ${name}`, exact: true })).toBeVisible();
  await expect(page.getByRole("table").getByText("Built-in", { exact: true })).toHaveCount(0);
  await page.goto(`/scripts?q=${encodeURIComponent(`Copy of ${name}`)}&source=builtin`);
  await expect(page.getByText("No scripts match these filters")).toBeVisible();
});

test("a built-in script is put on a schedule from the console", async () => {
  const page = admin;
  const all = ((await (await page.request.get("/api/v1/scripts?source=builtin")).json()) as { items: { id: string; name: string; shell: string }[] }).items;
  const script = all[0]!;
  const platform = ["powershell", "pwsh", "cmd"].includes(script.shell) ? "Windows" : "Linux";

  await page.goto("/scheduled");
  await page.getByRole("button", { name: "New scheduled task" }).first().click();
  const dialog = page.getByRole("dialog", { name: "New scheduled task" });
  await dialog.getByLabel(/^Name/).fill("A built-in script, nightly");
  await dialog.getByLabel(/^Organization/).selectOption({ label: "Contoso Dental Group" });
  // The picker offers the shared library to an organization's task, in groups, and typing narrows it.
  const picker = dialog.getByLabel(/^Script/);
  await expect(picker.locator("optgroup").first()).toBeAttached();
  await dialog.getByRole("searchbox").fill(script.name);
  await picker.selectOption({ label: `${script.name} (${platform}) · Built-in` });
  await expect(dialog.getByText("Built-in", { exact: true })).toBeVisible();
  await dialog.getByRole("button", { name: "Save", exact: true }).click();

  // Saving a task asks for a second factor again unless one was confirmed in the last minutes; the save then goes on.
  const stepUp = page.getByRole("dialog", { name: "Confirm it is you" });
  const saved = page.getByText("Saved A built-in script, nightly.");
  await expect(stepUp.or(saved)).toBeVisible();
  if (await stepUp.isVisible()) {
    await stepUp.getByLabel(/Code from your authenticator app/).fill(await nextCode(page, ADMIN.email));
    await stepUp.getByRole("button", { name: "Confirm" }).click();
  }
  await expect(saved).toBeVisible();
  const row = page.getByRole("row", { name: /A built-in script, nightly/ });
  await expect(row.getByRole("link", { name: script.name, exact: true })).toHaveAttribute("href", `/scripts/${script.id}`);
  const tasks = ((await (await page.request.get("/api/v1/scheduled-tasks")).json()) as { items: { id: string; name: string; scriptId: string; scriptChanged: boolean; scriptMissing: boolean }[] }).items;
  const task = tasks.find((t) => t.name === "A built-in script, nightly");
  expect(task).toMatchObject({ scriptId: script.id, scriptChanged: false, scriptMissing: false });
  taskId = task!.id;
});
