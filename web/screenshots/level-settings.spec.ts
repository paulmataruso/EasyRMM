// The settings that live on their level's page (ADR-0143, slice L2), at 1440 x 900 in both themes and at phone width. The API is answered
// from the data below; no server runs. Run with `npx vite build`, then
// `EASYRMM_LEVEL_SHOTS=<dir> npx playwright test -c playwright.screenshots.config.ts level-settings`.

import { test, expect, type Page, type Route } from "@playwright/test";
import { organizations, session, sites, NOW } from "./demo";

const OUT = process.env.EASYRMM_LEVEL_SHOTS;
const ORG = "o-cedar";
const SITE = "s-cedar";
const ago = (h: number) => new Date(NOW.getTime() - h * 3_600_000).toISOString();
const list = (items: unknown[]) => ({ items });

const policy = (id: string, name: string, identifier: string, extra: object = {}) => ({
  id, organizationId: ORG, catalogEntryId: "e1", entryName: name, identifier, source: "winget", entryEnabled: true, scope: "org",
  siteId: null, siteName: "", groupId: null, groupName: "", action: "install", enabled: true, autoInstall: false,
  lastAppliedAt: ago(20), lastAppliedDevices: 14, ...extra,
});

const window_ = (id: string, name: string, siteName: string, extra: object = {}) => ({
  id, organizationId: ORG, siteId: SITE, siteName, name, kind: "weekly", days: [6], start: "22:00", lengthMinutes: 240,
  enabled: true, purpose: "both", active: false, createdAt: ago(500), canEdit: true, ...extra,
});

const logs = {
  set: { retentionDays: 90, mode: null, deviceDailyBytes: null, organizationDailyBytes: null, maxSizeBytes: null, sharePercent: null },
  effective: { retentionDays: 90, mode: "store", deviceDailyBytes: 268_435_456, organizationDailyBytes: 0, maxSizeBytes: 0, sharePercent: 0 },
  storeReady: true,
};

function answer(method: string, path: string): unknown {
  if (method !== "GET") return undefined;
  const org = /^\/organizations\/([^/]+)(\/sites)?$/.exec(path);
  if (org) return org[2] ? list(sites.filter((s) => s.organizationId === org[1])) : organizations.find((o) => o.id === org[1]);
  const site = /^\/sites\/([^/]+)(\/device-groups)?$/.exec(path);
  if (site) return site[2] ? list([]) : sites.find((s) => s.id === site[1]);
  if (path.endsWith("/log-settings")) return logs;
  if (path.endsWith("/syslog-destinations")) return list([]);
  if (path.endsWith("/rdp-credentials-settings")) return { sharedEnabled: false };
  if (path.startsWith("/wallpaper/organizations/")) return { design: "Cedar Valley help desk", show: true };
  switch (path) {
    case "/setup":
      return { required: false, passwordMinLength: 12 };
    case "/auth/session":
      return session;
    case "/auth/options":
      return { passwordResetAvailable: true, mfaRequired: true, passwordMinLength: 12, webauthn: { available: true, reason: "" } };
    case "/auth/sso":
      return { providers: [] };
    case "/organizations":
      return list(organizations);
    case "/sites":
      return list(sites);
    case "/devices":
    case "/enrollment-requests":
    case "/alerts/devices":
    case "/devices/recent-connections":
      return list([]);
    case "/enrollment-requests/waiting":
      return { waiting: 0 };
    case "/alerts/summary":
      return { active: 0, critical: 0, warning: 0, acknowledged: 0, devices: 0 };
    case "/patching":
      return { configured: false };
    case "/patching/package-gaps":
      return list([]);
    case "/help-requests/count":
      return { open: 0 };
    case "/updater/status":
      return { installed: false, held: false, version: "1.0.0-rc.64", requestsEnabled: false };
    case "/device-tree":
      return { groups: [], counts: [] };
    case "/settings/certificates":
      return { mode: "internal", managed: false, names: [], canAcme: true };
    case "/software/catalog":
      return list([{ id: "e1", organizationId: ORG, name: "7-Zip", identifier: "7zip.7zip", source: "winget", versionConstraint: "", installCommand: "", uninstallCommand: "", notes: "", enabled: true, createdAt: ago(900), updatedAt: ago(900) }]);
    case "/software/policies":
      return list([
        policy("p1", "7-Zip", "7zip.7zip", { autoInstall: true }),
        policy("p2", "Mozilla Firefox", "Mozilla.Firefox", { action: "update", scope: "site", siteId: SITE, siteName: "Central branch" }),
        policy("p3", "TeamViewer", "TeamViewer.TeamViewer", { action: "remove", lastAppliedAt: null, lastAppliedDevices: null }),
      ]);
    case "/software/autoinstall":
      return list([{ kind: "policy", id: "p1", name: "7-Zip", source: "winget", scope: "org", siteName: "", groupName: "", inherited: false, installs: true }]);
    case "/maintenance-windows":
      return { windows: [window_("w1", "Saturday patching", "Central branch"), window_("w2", "Switch replacement", "Central branch", { kind: "once", days: [], startsAt: "2026-11-21T06:00", lengthMinutes: 90, purpose: "notifications" })] };
    default:
      return undefined;
  }
}

async function open(page: Page, theme: "dark" | "light", path: string) {
  await page.addInitScript((t) => window.localStorage.setItem("easyrmm.theme", t), theme);
  await page.clock.setFixedTime(NOW);
  await page.route("**/api/v1/**", (route: Route) => {
    const req = route.request();
    const p = new URL(req.url()).pathname.replace(/^\/api\/v1/, "");
    const body = answer(req.method(), p);
    if (body === undefined) console.log("unanswered", p);
    if (body === undefined) return route.fulfill({ status: 404, contentType: "application/json", body: JSON.stringify({ error: { code: "not_found", message: "Not in the demo data." } }) });
    return route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(body) });
  });
  await page.goto(path);
  await page.locator("main h1").waitFor();
  await page.waitForLoadState("networkidle");
  await page.waitForTimeout(400);
}

const PAGES = [
  { shot: "org-software", path: `/organizations/${ORG}?tab=software`, shows: "Installs on check-in" },
  { shot: "site-software", path: `/sites/${SITE}?tab=software`, shows: "Installs on check-in" },
  { shot: "site-maintenance-windows", path: `/sites/${SITE}?tab=maintenance-windows`, shows: "Saturday patching" },
  { shot: "org-maintenance-windows", path: `/organizations/${ORG}?tab=maintenance-windows`, shows: "Saturday patching" },
  { shot: "org-logs", path: `/organizations/${ORG}?tab=logs`, shows: "How logs are kept" },
  { shot: "org-remote-access", path: `/organizations/${ORG}?tab=remote-access`, shows: "Cedar Valley help desk" },
];

test.use({ viewport: { width: 1440, height: 900 }, timezoneId: "America/Chicago", locale: "en-US" });

for (const theme of ["dark", "light"] as const) {
  test.describe(theme, () => {
    test.use({ colorScheme: theme });
    for (const p of PAGES) {
      test(p.shot, async ({ page }) => {
        await open(page, theme, p.path);
        await expect(page.getByText(p.shows).first()).toBeVisible();
        if (OUT) await page.screenshot({ path: `${OUT}/${p.shot}-${theme}.png`, animations: "disabled", caret: "hide" });
        // Nothing scrolls sideways.
        expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
      });
    }
  });
}

test.describe("phone", () => {
  test.use({ viewport: { width: 390, height: 844 }, colorScheme: "dark" });
  for (const p of PAGES) {
    test(p.shot, async ({ page }) => {
      await open(page, "dark", p.path);
      await expect(page.getByText(p.shows).first()).toBeVisible();
      if (OUT) await page.screenshot({ path: `${OUT}/${p.shot}-phone.png`, fullPage: true, animations: "disabled", caret: "hide" });
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    });
  }
});
