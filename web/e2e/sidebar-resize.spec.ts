// The main sidebar's drag handle, with a device open (so its sections column is beside the sidebar). It runs against the
// server console.spec.ts leaves behind (it sorts first): the device dt-reception-01 is the one that story creates.

import { expect, test, type Page } from "@playwright/test";
import { nextCode } from "./authenticator";

const ADMIN = { email: "alex@example.com", password: "harbor lantern quietly 42" };

let admin: Page;
test.describe.configure({ mode: "serial" });
test.beforeAll(async ({ browser }) => {
  const context = await browser.newContext({ viewport: { width: 1440, height: 900 } });
  admin = await context.newPage();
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

async function width(page: Page, selector: string): Promise<number> {
  return (await page.locator(selector).first().boundingBox())?.width ?? 0;
}

test("the main sidebar can be dragged, kept, narrowed to a rail and reset, with a device open", async () => {
  const page = admin;
  await page.goto("/devices");
  const tree = page.getByRole("tree", { name: /Devices/ });
  await tree.getByRole("treeitem", { name: /^Contoso Dental Group/ }).click();
  const reception = tree.getByRole("treeitem", { name: /^Reception/ });
  if ((await reception.count()) === 0 || (await reception.first().getAttribute("aria-expanded")) === "false") {
    await page.keyboard.press("ArrowRight");
  }
  await tree.getByRole("treeitem", { name: /^dt-reception-01/ }).click();
  await expect(page).toHaveURL(/\/devices\/[0-9a-f-]{36}/);

  const handle = page.getByRole("separator", { name: "Resize the main menu" });
  const main = page.locator("main");
  await expect(handle).toBeVisible();
  const sections = page.locator("div.w-52.shrink-0");
  await expect(sections.first()).toBeVisible();

  // Drag the handle wider.
  const box = (await handle.boundingBox())!;
  const y = box.y + box.height / 2;
  const startX = box.x + box.width / 2;
  await page.mouse.move(startX, y);
  await page.mouse.down();
  await page.mouse.move(startX + 80, y, { steps: 6 });
  await page.mouse.up();
  const wide = await width(page, "aside nav[aria-label=Main]");
  expect(wide).toBeGreaterThan(300);
  await expect(sections.first()).toBeVisible();
  expect((await main.boundingBox())!.width).toBeGreaterThan(400);

  // It is kept across a reload.
  await page.reload();
  expect(Math.abs((await width(page, "aside nav[aria-label=Main]")) - wide)).toBeLessThan(2);

  // Narrow it to the rail: the icons stay, with names, and the main menu is still usable.
  await handle.focus();
  await page.keyboard.press("Home");
  await expect.poll(() => width(page, "aside nav[aria-label=Main]")).toBeLessThan(80);
  await expect(page.locator("aside nav[aria-label=Main]").getByRole("link", { name: "Devices" })).toBeVisible();
  await expect(page.locator("aside nav[aria-label=Main]").getByRole("link", { name: "Alerts" })).toBeVisible();
  await expect(sections.first()).toBeVisible();
  expect((await main.boundingBox())!.width).toBeGreaterThan(600);
  await page.locator("aside nav[aria-label=Main]").getByRole("link", { name: "Alerts" }).click();
  await expect(page).toHaveURL(/\/alerts/);

  // Reset: Enter on the handle goes back to the automatic width.
  await handle.focus();
  await page.keyboard.press("Enter");
  await expect.poll(() => width(page, "aside nav[aria-label=Main]")).toBeGreaterThanOrEqual(239);
  expect(await page.evaluate(() => localStorage.getItem("easyrmm.sidebar.width"))).toBeNull();
});
