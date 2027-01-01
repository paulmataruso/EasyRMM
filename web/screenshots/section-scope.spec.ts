// The work sections following the Organizations tree (ADR-0143, slice L3), at 1440 x 900 in both themes and at phone
// width. The API is answered from the data below; no server runs. Run with `npx vite build`, then
// `EASYRMM_SECTION_SHOTS=<dir> npx playwright test -c playwright.screenshots.config.ts section-scope`.

import { test, expect, type Page, type Route } from "@playwright/test";
import { devices, organizations, session, sites, NOW } from "./demo";

const OUT = process.env.EASYRMM_SECTION_SHOTS;
const ORG = "o-cedar";
const SITE = "s-cedar";
const GROUP = "g-desks";
const ago = (h: number) => new Date(NOW.getTime() - h * 3_600_000).toISOString();
const list = (items: unknown[]) => ({ items });
const group = { id: GROUP, siteId: SITE, organizationId: ORG, name: "Circulation desks" };

const task = (id: string, name: string, extra: object = {}) => ({
  id, organizationId: ORG, organizationName: "Cedar Valley Library", siteId: SITE, siteName: "Central branch", name,
  schedule: { kind: "weekly", days: [6], at: "22:00" }, stepKind: "restart", step: {}, scriptId: null, scriptName: "",
  scriptArgs: [], targets: { deviceIds: [] }, timezone: "America/Chicago", state: "active", nextRunAt: ago(-30),
  ownerEmail: "sam.okafor@example.com", canEdit: true, scriptMissing: false, scriptChanged: false, needsApproval: false, approved: false, ...extra,
});

const workflow = (id: string, organizationId: string, name: string, enabled: boolean) => ({
  id, organizationId, name, description: "Check the computer, then tell the help desk.", graph: { nodes: [{}, {}, {}], edges: [] },
  enabled, canManage: true, updatedAt: ago(40), createdAt: ago(400),
});

const deployment = (id: string, name: string, scope: string, extra: object = {}) => ({
  id, organizationId: ORG, name, scope, siteId: null, siteName: "", groupId: null, groupName: "",
  config: { products: ["O365BusinessRetail"], channel: "current", edition: "64", languages: ["en-us"], activation: { mode: "user" } },
  source: "microsoft", autoInstall: false, enabled: true, lastInstalledAt: ago(30), lastInstalledDevices: 6, ...extra,
});

const session_ = (id: string, deviceName: string, linkName: string, hours: number) => ({
  id, deviceName, linkName, state: "requested", requestedAt: ago(hours), expiresAt: "2030-01-01T00:00:00Z", elevated: true,
  engine: "", engineNote: "", steps: {}, cleanup: "", endReason: "",
});

function answer(method: string, path: string, query: URLSearchParams): unknown {
  if (method !== "GET") return undefined;
  const qa = /^\/organizations\/([^/]+)\/quickassist\/sessions$/.exec(path);
  if (qa) {
    return { sessions: qa[1] === ORG ? [session_("q1", "KIM-LAPTOP", "Call from the front desk", 0.1)] : qa[1] === "o-harbor" ? [session_("q2", "DR-PARK-PC", "Dr. Park", 0.3)] : [] };
  }
  const groups = /^\/sites\/([^/]+)\/device-groups$/.exec(path);
  if (groups) return list(groups[1] === SITE ? [group] : []);
  const dev = /^\/devices\/(d-[^/]+)$/.exec(path);
  if (dev) return devices.find((d) => d.id === dev[1]);
  switch (path) {
    case "/setup":
      return { required: false, passwordMinLength: 12 };
    case "/auth/session":
      return { ...session, permissions: [...session.permissions, "automation.view", "automation.manage", "log.view", "quickassist.view", "quickassist.link.create", "quickassist.session"], globalPermissions: [] };
    case "/auth/options":
      return { passwordResetAvailable: true, mfaRequired: true, passwordMinLength: 12, webauthn: { available: true, reason: "" } };
    case "/auth/sso":
      return { providers: [] };
    case "/organizations":
      return list(organizations);
    case "/sites":
      return list(sites.filter((s) => !query.get("organizationId") || s.organizationId === query.get("organizationId")));
    case "/devices":
      return list(query.get("groupId") === GROUP ? devices.filter((d) => d.siteId === SITE) : []);
    case "/device-tree":
      return { groups: [group], counts: sites.map((s) => ({ siteId: s.id, groupId: s.id === SITE ? GROUP : null, total: devices.filter((d) => d.siteId === s.id).length, online: devices.filter((d) => d.siteId === s.id && d.online).length })) };
    case "/scheduled-tasks":
      return list([task("t1", "Restart public computers", { targets: { deviceIds: [], selection: { kind: "group", id: GROUP } } }), task("t2", "Weekly branch restart")]);
    case "/automations":
      return list([workflow("w1", "o-alder", "Tell us when the server is offline", true), workflow("w2", ORG, "Clean up a full disk", true), workflow("w3", "o-harbor", "Restart the imaging service", false)]);
    case "/software/catalog":
      return list([{ id: "e1", organizationId: ORG, name: "7-Zip", identifier: "7zip.7zip", source: "winget", versionConstraint: "", installCommand: "", uninstallCommand: "", notes: "", enabled: true, createdAt: ago(900), updatedAt: ago(900) }]);
    case "/software/office/options":
      return { products: [{ id: "O365BusinessRetail", name: "Microsoft 365 Apps for business", role: "suite" }], channels: [{ id: "current", name: "Current Channel" }] };
    case "/software/office/deployments":
      return list([
        deployment("x1", "Everyone's Office", "org"),
        deployment("x2", "Central branch Office", "site", { siteId: SITE, siteName: "Central branch" }),
        deployment("x3", "North branch Office", "site", { siteId: "s-cedar-n", siteName: "North branch" }),
      ]);
    case "/quickassist/waiting":
      return { waiting: 2 };
    case "/quickassist/settings":
      return { mode: "own_test" };
    case "/logs/overview":
      return {
        since: ago(24), until: NOW.toISOString(), bucket: "hour", total: 1840, bytes: 2_400_000, levels: { info: 1825, warn: 12, error: 3 }, codes: [],
        series: Array.from({ length: 24 }, (_, i) => ({ time: ago(24 - i), level: "info", events: 40 + ((i * 37) % 90) })),
        sources: [{ source: "windows.system", events: 1200, bytes: 1_600_000, errors: 3, devices: 2 }, { source: "windows.security", events: 640, bytes: 800_000, errors: 0, devices: 1 }], apps: [],
        devices: [{ deviceId: "d-cvl-circ", name: "CVL-CIRC-01", events: 1840, errors: 3, warnings: 12 }],
      };
    case "/enrollment-requests/waiting":
      return { waiting: 0 };
    case "/alerts/summary":
      return { active: 0, critical: 0, warning: 0, acknowledged: 0, devices: 0 };
    case "/alerts/devices":
      return list([]);
    case "/patching":
      return { configured: false };
    case "/help-requests/count":
      return { open: 0 };
    case "/updater/status":
      return { installed: false, held: false, version: "1.0.0-rc.64", requestsEnabled: false };
    default:
      return undefined;
  }
}

async function open(page: Page, theme: "dark" | "light", path: string) {
  await page.addInitScript((t) => window.localStorage.setItem("easyrmm.theme", t), theme);
  await page.clock.setFixedTime(NOW);
  await page.route("**/api/v1/**", (route: Route) => {
    const req = route.request();
    const u = new URL(req.url());
    const p = u.pathname.replace(/^\/api\/v1/, "");
    const body = answer(req.method(), p, u.searchParams);
    if (body === undefined) console.log("unanswered", p);
    if (body === undefined) return route.fulfill({ status: 404, contentType: "application/json", body: JSON.stringify({ error: { code: "not_found", message: "Not in the demo data." } }) });
    return route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(body) });
  });
  await page.goto(path);
  await page.locator("main h1").waitFor();
  await page.waitForLoadState("networkidle");
  await page.waitForTimeout(400);
}

const at = `organizationId=${ORG}&siteId=${SITE}`;
const PAGES = [
  { shot: "scheduled-site", path: `/scheduled?${at}`, shows: "Weekly branch restart" },
  { shot: "scheduled-group", path: `/scheduled?${at}&groupId=${GROUP}`, shows: "Names this group" },
  { shot: "automations-all", path: "/automations", shows: "Clean up a full disk" },
  { shot: "software-catalog-site", path: `/software?${at}`, shows: "7-Zip" },
  { shot: "software-office-site", path: `/software?tab=office&${at}`, shows: "Central branch Office" },
  { shot: "quickassist-all", path: "/quickassist", shows: "KIM-LAPTOP" },
  { shot: "logging-group", path: `/logs?${at}&groupId=${GROUP}`, shows: "Logs of the group Circulation desks" },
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
