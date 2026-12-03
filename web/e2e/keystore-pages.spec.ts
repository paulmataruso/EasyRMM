// ADR-0081, slice 3: the keystore's console pages, in the browser. The console and server are the real ones (the server
// console.spec.ts leaves behind; no keystore runs there). The organization's own switch is answered by the real server,
// including its refusal to turn the two-person rule on without two approvers and the step-up it asks for. The alert and
// notice lists are answered by the test, which also catches the resolve call: what is checked is what the console sends.

import { expect, test, type Page, type Route } from "@playwright/test";
import { nextCode } from "./authenticator";

const ADMIN = {
  email: "alex@example.com",
  password: "harbor lantern quietly 42",
};

let admin: Page;
test.describe.configure({ mode: "serial" });
test.beforeAll(async ({ browser }) => {
  admin = await (await browser.newContext()).newPage();
  await admin.goto("/login");
  await admin.getByLabel(/^Email/).fill(ADMIN.email);
  await admin.getByLabel(/^Password/).fill(ADMIN.password);
  await admin.getByRole("button", { name: "Sign in" }).click();
  await admin
    .getByLabel(/^Verification code/)
    .fill(await nextCode(admin, ADMIN.email));
  await admin.getByRole("button", { name: "Verify" }).click();
  await expect(admin).toHaveURL(/\/$/);
});
test.afterAll(async () => {
  await admin.context().close();
});

const json = (route: Route, body: unknown, status = 200) =>
  route.fulfill({
    status,
    contentType: "application/json",
    body: JSON.stringify(body),
  });

test("Settings > Keystore says the keystore is away and lists nothing to resolve", async () => {
  const page = admin;
  await page.goto("/settings?tab=keystore");
  await expect(
    page.getByRole("heading", { name: "Keystore" }).first(),
  ).toBeVisible();
  await expect(page.getByText("The keystore does not answer")).toBeVisible();
  await expect(page.getByText("No open keystore alerts")).toBeVisible();
});

test("an alert is resolved from the console", async () => {
  const page = admin;
  const resolved: string[] = [];
  let open = true;
  await page.route("**/api/v1/keystore/alerts", (route) =>
    json(route, {
      alerts: open
        ? [
            {
              id: "5c1f0000-0000-4000-8000-000000000001",
              kind: "keystore_sealed",
              subject: "keystore",
              severity: "critical",
              detail: "The keystore has been sealed for more than 15 minutes.",
              openedAt: new Date().toISOString(),
            },
          ]
        : [],
    }),
  );
  await page.route("**/api/v1/keystore/alerts/*/resolve", (route) => {
    resolved.push(new URL(route.request().url()).pathname);
    open = false;
    return route.fulfill({ status: 204 });
  });
  await page.goto("/settings?tab=keystore");
  await page
    .getByRole("button", { name: "Resolve: The keystore is sealed" })
    .click();
  await expect(page.getByText("No open keystore alerts")).toBeVisible();
  expect(resolved).toEqual([
    "/api/v1/keystore/alerts/5c1f0000-0000-4000-8000-000000000001/resolve",
  ]);
});

test("the organization's Recovery keys tab shows the switch off and the real server refuses it without two approvers", async () => {
  const page = admin;
  await page.goto("/organizations");
  await page
    .getByRole("link", { name: "Contoso Dental Group" })
    .first()
    .click();
  await expect(page).toHaveURL(/\/organizations\/[0-9a-f-]{36}$/);
  await page.getByRole("tab", { name: "Recovery keys" }).click();
  await expect(page).toHaveURL(/\?tab=recovery-keys$/);
  const sw = page.getByRole("checkbox", {
    name: /Ask a second person to approve each read/,
  });
  await expect(sw).not.toBeChecked();
  await expect(page.getByText(/We recommend turning it on/)).toBeVisible();
  await expect(page.getByText("No recovery key has been read")).toBeVisible();

  await sw.click();
  const stepUp = page.getByRole("dialog", { name: "Confirm it is you" });
  await stepUp
    .getByLabel(/Code from your authenticator app/)
    .fill(await nextCode(page, ADMIN.email));
  await stepUp.getByRole("button", { name: "Confirm" }).click();
  await expect(
    page.getByText(/at least two people in this organization/),
  ).toBeVisible();
  await expect(sw).not.toBeChecked();
});

// The device's escrow records, one row per volume with its protectors: a verified key that can be revealed, a stale
// one, a LUKS volume that cannot be escrowed (with its reason), and a key marked to be replaced. The device and its
// inventory are the same stand-ins recovery-key-reveal.spec.ts uses; no key, ciphertext or fingerprint is in the answer.
test("the device page lists each volume's escrow record and its protectors", async () => {
  const page = admin;
  const id = "00000000-0000-4000-8000-0000000000e2";
  const now = new Date().toISOString();
  const agent = {
    version: "1.4.0",
    arch: "amd64",
    sha256: "",
    online: true,
    lastSeenAt: now,
    enrolledAt: now,
    update: null,
    accepts: null,
    powerShell7: null,
  };
  const device = {
    id,
    organizationId: "o1",
    organizationName: "Northwind Traders",
    siteId: "s1",
    siteName: "Head office",
    deviceGroupId: null,
    name: "LAPTOP-9",
    hostname: "laptop-9",
    osDescription: "Windows 11 Pro",
    platform: "windows",
    online: true,
    agent,
    remoteAgent: true,
    remoteOnline: true,
    lastSeenAt: now,
    createdAt: now,
    updatedAt: now,
    canDesktop: false,
    canTerminal: false,
    canFiles: false,
    canRunScripts: false,
    canUpdateAgent: false,
    canReconnectRemote: false,
    canRepairPatching: false,
    canRepairEasyRmm: false,
    remote: null,
    canManageSoftware: false,
    canCheckHardening: false,
    canHarden: false,
    canRemove: false,
    removal: null,
    hardening: null,
    diskHealth: null,
  };
  await page.route(`**/api/v1/devices/${id}`, (route) => json(route, device));
  await page.route(`**/api/v1/devices/${id}/inventory`, (route) =>
    json(route, {
      inventory: {
        system: { manufacturer: "Dell Inc.", model: "Latitude", serial: "X1", biosVendor: "Dell Inc.", biosVersion: "1", biosDate: "2024-01-01", virtualization: "" },
        cpu: { model: "Intel(R) Core(TM)", sockets: 1, cores: 4, threads: 8 },
        memoryBytes: 16 * 1024 ** 3,
        os: { name: "Windows 11 Pro", id: "windows", version: "23H2", kernel: "10.0.22631", timezone: "UTC" },
        disks: [],
        interfaces: [],
        gateways: [],
        dnsServers: [],
        packageManager: "windows",
        packageCount: 1,
        receivedAt: now,
      },
      metrics: null,
    }),
  );
  await page.route(`**/api/v1/devices/${id}/disks`, (route) =>
    json(route, { items: [] }),
  );
  await page.route(`**/api/v1/devices/${id}/escrow`, (route) =>
    json(route, {
      applicable: true,
      canRead: true,
      twoPerson: false,
      keystore: {
        state: "unsealed",
        mode: "tpm",
        recoveryVerified: true,
        fileMode: false,
      },
      volumes: [
        {
          id: "v1",
          kind: "bitlocker",
          mount: "C:",
          status: "encrypted",
          state: "verified",
          reportedAt: now,
          protectors: [
            {
              id: "{AAAAAAAA-0000-0000-0000-000000000001}",
              state: "verified",
              verifiedAt: now,
              rotationDue: true,
            },
          ],
        },
        {
          id: "v2",
          kind: "bitlocker",
          mount: "D:",
          status: "encrypted",
          state: "stale",
          reportedAt: now,
          protectors: [
            { id: "{AAAAAAAA-0000-0000-0000-000000000002}", state: "stale" },
          ],
        },
        {
          id: "v3",
          kind: "luks",
          mount: "/data",
          status: "locked",
          state: "cannot_escrow",
          reportedAt: now,
          reason: "Only a passphrase unlocks this volume.",
          protectors: [],
        },
      ],
    }),
  );
  await page.goto(`/devices/${id}?tab=hardware`);
  const card = page
    .getByText("Disk recovery keys")
    .locator("xpath=ancestor::*[.//table][1]");
  await expect(
    card.getByRole("row", { name: /C:.*Verified.*Will be replaced/ }),
  ).toBeVisible();
  await expect(card.getByRole("row", { name: /D:.*Stale/ })).toBeVisible();
  await expect(
    card.getByRole("row", { name: /\/data.*Cannot escrow.*Only a passphrase/ }),
  ).toBeVisible();
  // Only the verified key can be revealed.
  await expect(
    page.getByRole("button", { name: /Reveal the recovery key of/ }),
  ).toHaveCount(1);
  // No key, ciphertext or fingerprint reaches the page.
  await expect(page.locator("body")).not.toContainText(
    /ciphertext|fingerprint/i,
  );
});
