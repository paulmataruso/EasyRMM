// The keystore, in a real browser against real keystores (ADR-0081; scripts/e2e/start-server.sh with
// EASYRMM_E2E_KEYSTORE=1; web/playwright.keystore.config.ts):
//
//   deployment A  the keystore is set up from the console with a passphrase, its recovery file is downloaded, the
//                 keystore process is stopped and comes back sealed, a wrong passphrase is refused and the right one
//                 opens it, the protection is changed to a new passphrase (the old one then opens nothing), a computer
//                 escrows a recovery key, and the keystore is restored from the file as after a lost passphrase: the
//                 kept key is checked again, and one with nothing kept for it is flagged;
//   deployment B  a new server on a fresh database, its keystore never set up, restores A's keystore from the file the
//                 browser downloaded, and the console says its escrow was checked again.
//
// Each deployment is a real server on its own database with a real keystore process; no TPM, so a passphrase. The
// story is ordered: each step builds on the last.

import { readFileSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { expect, test, type Page } from "@playwright/test";
import { enrollAuthenticator, nextCode } from "../e2e/authenticator";
import { enrollLaptop, escrow, LATER_PROTECTOR, PROTECTOR, reportVolume } from "./device";

const WEB_A = `http://127.0.0.1:${Number(process.env.EASYRMM_E2E_KS_WEB_PORT ?? 4273)}`;
const WEB_B = `http://127.0.0.1:${Number(process.env.EASYRMM_E2E_KS_WEB_PORT ?? 4273) + 1}`;
const ADMIN_A = { name: "Alex Rivera", email: "alex@keystore-a.example", password: "harbor lantern quietly 42" };
const ADMIN_B = { name: "Bo Nakamura", email: "bo@keystore-b.example", password: "copper meadow steadily 77" };
const FIRST_PASSPHRASE = "first passphrase for the keystore";
const SECOND_PASSPHRASE = "second passphrase for the keystore";
const RESTORED_PASSPHRASE = "passphrase of the restored keystore";
const REPLACEMENT_PASSPHRASE = "passphrase chosen after losing one";

const runDir = (deployment: "a" | "b") => new URL(`./.run/${deployment}/`, import.meta.url);

test.describe.configure({ mode: "serial" });

let a: Page;
let b: Page;
let recoveryFile = "";
let recoveryCode = "";

test.beforeAll(async ({ browser }) => {
  a = await (await browser.newContext({ baseURL: WEB_A, acceptDownloads: true })).newPage();
  b = await (await browser.newContext({ baseURL: WEB_B, acceptDownloads: true })).newPage();
});
test.afterAll(async () => {
  await a.context().close();
  await b.context().close();
});

/** First-run setup of a deployment: its administrator, with an authenticator, signed in. */
async function firstRun(page: Page, deployment: "a" | "b", who: typeof ADMIN_A) {
  await page.goto("/organizations");
  await expect(page).toHaveURL(/\/setup$/);
  const token = readFileSync(new URL("./data/setup-token", runDir(deployment)), "utf8").trim();
  await page.getByLabel(/^Setup token/).fill(token);
  await page.getByLabel(/^First organization/).fill("Northwind Traders");
  await page.getByLabel(/^Your name/).fill(who.name);
  await page.getByLabel(/^Email/).fill(who.email);
  await page.getByLabel(/^Password/).fill(who.password);
  await page.getByLabel(/^Confirm password/).fill(who.password);
  await page.getByRole("button", { name: "Create administrator" }).click();
  await expect(page).toHaveURL(/\/login$/);
  await page.getByLabel(/^Password/).fill(who.password);
  await page.getByRole("button", { name: "Sign in" }).click();
  await expect(page).toHaveURL(/\/login\/mfa-setup$/);
  await enrollAuthenticator(page, who.email);
  await expect(page.getByRole("heading", { name: "Dashboard" })).toBeVisible();
}

/** Answers the second-factor check the server asks for before each keystore operation, when it asks. */
async function confirmIfAsked(page: Page, email: string) {
  const dialog = page.getByRole("dialog", { name: "Confirm it is you" });
  const asked = await dialog
    .waitFor({ state: "visible", timeout: 5_000 })
    .then(() => true)
    .catch(() => false);
  if (!asked) return;
  await dialog.getByLabel(/Code from your authenticator app/).fill(await nextCode(page, email));
  await dialog.getByRole("button", { name: "Confirm" }).click();
  await expect(dialog).toBeHidden();
}

async function keystoreTab(page: Page) {
  await page.goto("/settings?tab=keystore");
  const main = page.getByRole("main");
  await expect(main.getByRole("heading", { name: "Keystore", exact: true }).first()).toBeVisible();
  return main;
}

const keystoreState = async (page: Page) => ((await (await page.request.get("/api/v1/keystore")).json()) as { state: string }).state;

/** Stops the keystore process, which its supervisor starts again: sealed, as after a restart of the host. */
async function restartKeystore(page: Page, deployment: "a" | "b") {
  const pid = Number((await readFile(new URL("./keystore.pid", runDir(deployment)), "utf8")).trim());
  process.kill(pid, "SIGTERM");
  await expect.poll(() => keystoreState(page), { timeout: 30_000, intervals: [300, 500, 1000] }).toBe("sealed");
}

test("A: the administrator signs up and finds the keystore not set up", async () => {
  await firstRun(a, "a", ADMIN_A);
  const main = await keystoreTab(a);
  await expect(main.getByRole("button", { name: "Set up the keystore" })).toBeVisible();
  await expect(main.getByText("It is not set up yet, so recovery keys are not being kept.")).toBeVisible();
});

test("A: set up with a passphrase, download the recovery file and finish", async () => {
  const main = await keystoreTab(a);
  // No TPM here, so only the passphrase and the key file are offered; a short or unequal passphrase is refused.
  await expect(main.getByRole("radio", { name: /security chip/ })).toHaveCount(0);
  await main.getByRole("radio", { name: /A passphrase/ }).check();
  await main.getByLabel("Passphrase", { exact: true }).fill("too short");
  await main.getByLabel("Passphrase again").fill("too short");
  await main.getByRole("button", { name: "Set up the keystore" }).click();
  await expect(main.getByText("The passphrase must be at least 16 characters.")).toBeVisible();
  await main.getByLabel("Passphrase", { exact: true }).fill(FIRST_PASSPHRASE);
  await main.getByLabel("Passphrase again").fill(FIRST_PASSPHRASE);
  await main.getByRole("button", { name: "Set up the keystore" }).click();
  await confirmIfAsked(a, ADMIN_A.email);

  // Step 2: the recovery code is shown once; the finish waits for the file and the tick.
  await expect(main.getByText("This is the only time the recovery code is shown")).toBeVisible({ timeout: 90_000 });
  recoveryCode = (await main.getByTestId("recovery-code").innerText()).trim();
  expect(recoveryCode).toMatch(/^[0-9A-Z]{4}(-[0-9A-Z]{4}){5,}$/);
  const finish = main.getByRole("button", { name: "Finish setting up" });
  await expect(finish).toBeDisabled();
  const [download] = await Promise.all([a.waitForEvent("download"), main.getByRole("button", { name: "Download the recovery file" }).click()]);
  expect(download.suggestedFilename()).toMatch(/^easyrmm-keystore-recovery-\d{4}-\d{2}-\d{2}\.json$/);
  const path = await download.path();
  recoveryFile = path;
  const doc = JSON.parse(await readFile(path, "utf8")) as { format: string; recoveryCode: string; recoverySalt: string; bundles: { version: number }[] };
  expect(doc.format).toBe("easyrmm-keystore-recovery-file-v1");
  expect(doc.recoveryCode).toBe(recoveryCode);
  expect(doc.recoverySalt).not.toBe("");
  expect(doc.bundles.map((v) => v.version)).toEqual([1]);
  await expect(finish).toBeDisabled();
  await main.getByLabel(/I saved it off this server/).check();
  await finish.click();

  await expect(main.getByText("open", { exact: true })).toBeVisible();
  await expect(main.getByText("protected by a passphrase")).toBeVisible();
  await expect(main.getByRole("table", { name: "Key versions" }).getByText("v1")).toBeVisible();
  // Not a word of the code or the passphrase stays on the page.
  await expect(a.locator("body")).not.toContainText(recoveryCode);
});

test("A: after a restart the keystore is sealed; a wrong passphrase is refused and the right one opens it", async () => {
  await restartKeystore(a, "a");
  const main = await keystoreTab(a);
  await expect(main.getByText("The keystore is closed")).toBeVisible();
  const field = main.getByLabel("Keystore passphrase");
  await field.fill("not the passphrase at all");
  await main.getByRole("button", { name: "Open the keystore" }).click();
  await confirmIfAsked(a, ADMIN_A.email);
  await expect(main.getByText(/does not open the keystore/)).toBeVisible({ timeout: 60_000 });
  expect(await keystoreState(a)).toBe("sealed");
  await field.fill(FIRST_PASSPHRASE);
  await main.getByRole("button", { name: "Open the keystore" }).click();
  await expect(main.getByText("open", { exact: true })).toBeVisible({ timeout: 60_000 });
  expect(await keystoreState(a)).toBe("unsealed");
});

test("A: the protection is changed to a new passphrase, from the console, with no restore", async () => {
  const main = await keystoreTab(a);
  await main.getByRole("button", { name: "Change how the key is protected" }).click();
  // The current passphrase proves the person at the console knows it; a wrong one changes nothing.
  await main.getByLabel("Current passphrase").fill("not the passphrase at all");
  await main.getByRole("radio", { name: /A passphrase/ }).check();
  await main.getByLabel("Passphrase", { exact: true }).fill(SECOND_PASSPHRASE);
  await main.getByLabel("Passphrase again").fill(SECOND_PASSPHRASE);
  await main.getByRole("button", { name: "Change the protection" }).click();
  await confirmIfAsked(a, ADMIN_A.email);
  await expect(main.getByText("The current passphrase is not the keystore's.")).toBeVisible({ timeout: 60_000 });
  await main.getByLabel("Current passphrase").fill(FIRST_PASSPHRASE);
  await main.getByRole("button", { name: "Change the protection" }).click();
  await expect(main.getByRole("button", { name: "Change how the key is protected" })).toBeVisible({ timeout: 60_000 });
  expect(await keystoreState(a)).toBe("unsealed");

  // The old passphrase opens nothing now; the new one does.
  await restartKeystore(a, "a");
  const again = await keystoreTab(a);
  await again.getByLabel("Keystore passphrase").fill(FIRST_PASSPHRASE);
  await again.getByRole("button", { name: "Open the keystore" }).click();
  await expect(again.getByText(/does not open the keystore/)).toBeVisible({ timeout: 60_000 });
  await again.getByLabel("Keystore passphrase").fill(SECOND_PASSPHRASE);
  await again.getByRole("button", { name: "Open the keystore" }).click();
  await expect(again.getByText("open", { exact: true })).toBeVisible({ timeout: 60_000 });
  // The recovery file saved at setup still stands: the recovery code never changed.
  await expect(again.getByRole("table", { name: "Key versions" }).getByText(/verified|saved/)).toBeVisible();
});

test("A: a computer escrows a recovery key; a restore from the recovery file checks it again and flags one not kept", async () => {
  const laptop = await enrollLaptop(a);
  expect(await reportVolume(laptop, [PROTECTOR])).toEqual([PROTECTOR]);
  expect(await escrow(laptop, PROTECTOR)).toBe("verified");
  // A recovery password made later, which nothing is kept for yet.
  expect(await reportVolume(laptop, [PROTECTOR, LATER_PROTECTOR])).toEqual([LATER_PROTECTOR]);

  // The passphrase is "lost": the sealed keystore is restored from the recovery file.
  await restartKeystore(a, "a");
  const main = await keystoreTab(a);
  await main.getByRole("button", { name: "Restore with the recovery code" }).click();
  await main.getByRole("radio", { name: /A passphrase/ }).check();
  await main.getByLabel("Passphrase", { exact: true }).fill(REPLACEMENT_PASSPHRASE);
  await main.getByLabel("Passphrase again").fill(REPLACEMENT_PASSPHRASE);
  await main.getByLabel("Recovery file").setInputFiles(recoveryFile);
  await expect(main.getByText(/with its recovery code/)).toBeVisible();
  await main.getByRole("button", { name: "Restore the keystore" }).click();
  await confirmIfAsked(a, ADMIN_A.email);
  await expect(main.getByText("open", { exact: true })).toBeVisible({ timeout: 90_000 });

  // The server's half-minute loop opens the kept key with the restored keystore.
  await expect(main.getByText("1 key is fine")).toBeVisible({ timeout: 90_000 });
  await expect(main.getByText("1 not escrowed")).toBeVisible();
  const table = main.getByRole("table", { name: "Devices with a recovery key that is not fine" });
  await expect(table.getByRole("link", { name: "laptop-7" })).toBeVisible();
  await expect(table.getByText(LATER_PROTECTOR)).toBeVisible();
});

test("B: a new deployment on a fresh database restores A's keystore from the downloaded recovery file", async () => {
  await firstRun(b, "b", ADMIN_B);
  const main = await keystoreTab(b);
  await expect(main.getByRole("button", { name: "Set up the keystore" })).toBeVisible();
  await main.getByRole("button", { name: "Restore from a recovery file" }).click();
  await expect(main.getByRole("heading", { name: "Restore the keystore" })).toBeVisible();

  // Without the file, nothing is restored.
  await main.getByRole("radio", { name: /A passphrase/ }).check();
  await main.getByLabel("Passphrase", { exact: true }).fill(RESTORED_PASSPHRASE);
  await main.getByLabel("Passphrase again").fill(RESTORED_PASSPHRASE);
  await main.getByRole("button", { name: "Restore the keystore" }).click();
  await expect(main.getByText("Choose the recovery file.")).toBeVisible();

  await main.getByLabel("Recovery file").setInputFiles(recoveryFile);
  await expect(main.getByText(/1 key version, with its recovery code/)).toBeVisible();
  await main.getByRole("button", { name: "Restore the keystore" }).click();
  await confirmIfAsked(b, ADMIN_B.email);

  await expect(main.getByText("open", { exact: true })).toBeVisible({ timeout: 90_000 });
  await expect(main.getByText("protected by a passphrase")).toBeVisible();
  // The restored version is in use, its recovery proved by the code, and escrow was checked again (there is none yet).
  expect(await keystoreState(b)).toBe("unsealed");
  await expect(main.getByRole("table", { name: "Key versions" }).getByText(/verified/)).toBeVisible();
  await expect(main.getByText("Recovery keys after a restore")).toBeVisible();
  await expect(main.getByText("0 keys are fine")).toBeVisible();
  await expect(main.getByText(/after a restore/).first()).toBeVisible();

  // The restored keystore keeps working across a restart, with the passphrase chosen at the restore.
  await restartKeystore(b, "b");
  const sealed = await keystoreTab(b);
  await sealed.getByLabel("Keystore passphrase").fill(RESTORED_PASSPHRASE);
  await sealed.getByRole("button", { name: "Open the keystore" }).click();
  await expect(sealed.getByText("open", { exact: true })).toBeVisible({ timeout: 60_000 });
});
