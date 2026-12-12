// ADR-0080 (amended 2026-12-12): the Quick Assist splash's branding in Settings, against the real server. An administrator sets a
// title, a message and a logo, sees them in the preview, reloads and finds them kept, the server serves the logo back as a
// PNG it made itself, a file that is not a picture is refused with a reason, and the reset puts the default back.
// Runs after console.spec.ts, which leaves the signed-in administrator behind.

import { Buffer } from "node:buffer";
import { deflateSync } from "node:zlib";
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

function crc32(buf: Buffer): number {
  let c = ~0;
  for (const b of buf) {
    c ^= b;
    for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
  }
  return ~c >>> 0;
}

/** A solid-colour PNG of the given size, made here so the spec needs no fixture file. */
function png(width: number, height: number): Buffer {
  const chunk = (type: string, data: Buffer) => {
    const body = Buffer.concat([Buffer.from(type, "ascii"), data]);
    const len = Buffer.alloc(4);
    len.writeUInt32BE(data.length);
    const crc = Buffer.alloc(4);
    crc.writeUInt32BE(crc32(body));
    return Buffer.concat([len, body, crc]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 2; // RGB
  const row = Buffer.concat([Buffer.from([0]), Buffer.alloc(width * 3, 0x7f)]);
  const raw = Buffer.concat(Array.from({ length: height }, () => row));
  return Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), chunk("IHDR", ihdr), chunk("IDAT", deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]);
}

test("set the splash's title, message and logo, keep them, and reset to the default", async () => {
  const page = admin;
  await page.goto("/settings?tab=general");
  const card = page.getByRole("region", { name: "Quick Assist splash" });
  await expect(card).toBeVisible();
  const preview = card.getByLabel("Preview of the splash window");
  await expect(preview.getByTestId("preview-title")).toHaveText("EasyRMM remote support");

  await card.getByLabel("Title or company name").fill("Acme IT Support");
  await card.getByLabel("Message").fill("We are here to help you today.");
  await expect(preview.getByTestId("preview-title")).toHaveText("Acme IT Support");
  await expect(preview.getByTestId("preview-message")).toHaveText("We are here to help you today.");

  // A picture is previewed before it is saved.
  await card.getByLabel("Logo").setInputFiles({ name: "logo.png", mimeType: "image/png", buffer: png(300, 120) });
  await expect(preview.locator("img")).toBeVisible();
  await card.getByRole("button", { name: "Save splash" }).click();
  await expect(page.getByText("Saved. New sessions show it.")).toBeVisible();

  // Kept: a reload shows them, and the server serves the logo back as a PNG of its own making, scaled to fit 256 pixels.
  await page.reload();
  await expect(card.getByLabel("Title or company name")).toHaveValue("Acme IT Support");
  await expect(card.getByLabel("Message")).toHaveValue("We are here to help you today.");
  const logo = await page.request.get("/api/v1/quickassist/branding/logo");
  expect(logo.status()).toBe(200);
  expect(logo.headers()["content-type"]).toBe("image/png");
  const body = await logo.body();
  expect(body.readUInt32BE(16)).toBe(256); // the width
  expect(body.readUInt32BE(20)).toBe(102); // 300 by 120 fitted into 256 wide

  // The server refuses what is not a picture, whatever the page does.
  const csrf = (await (await page.request.get("/api/v1/auth/session")).json()).csrfToken as string;
  const bad = await page.request.post("/api/v1/quickassist/branding/logo", {
    headers: { "Content-Type": "application/octet-stream", "X-CSRF-Token": csrf },
    data: Buffer.from("MZ this is a program, not a picture"),
  });
  expect(bad.status()).toBe(422);

  // Reset asks first, then the default is back.
  await card.getByRole("button", { name: "Reset to default" }).click();
  await page.getByRole("dialog").getByRole("button", { name: "Reset" }).click();
  await expect(page.getByText("The default splash is back.")).toBeVisible();
  await expect(card.getByLabel("Title or company name")).toHaveValue("");
  await expect(preview.getByTestId("preview-title")).toHaveText("EasyRMM remote support");
  expect((await page.request.get("/api/v1/quickassist/branding/logo")).status()).toBe(404);
});
