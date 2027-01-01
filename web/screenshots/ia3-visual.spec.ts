// Before/after captures for the IA round-3 visual pass (impeccable): the device module-off tab (no longer vanishes when a
// Windows module is switched off) and an empty notification-channels card (the "way forward" now lives in the empty state).
// Not part of the README set. Run after `npm run build` with:
//   EASYRMM_IA3_OUT=<dir> npx playwright test -c playwright.screenshots.config.ts ia3-visual
// The API is answered from demo.ts; endpoints a focused page does not need are left to 404 (empty side cards), so this
// makes no claim about the whole server — it only frames the two surfaces the pass changed.

import { test, type Page, type Route } from "@playwright/test";
import {
  alerts,
  auditLog,
  byId,
  healthHistory,
  healthInventory,
  NOW,
  organizations,
  session,
  sites,
  TIME_ZONE,
} from "./demo";

const OUT = process.env.EASYRMM_IA3_OUT;
const DEVICE = "d-hdg-dc01"; // HDG-DC01: Windows, with the agent.
const list = (items: unknown[]) => ({ items });

// demo.ts's super administrator does not carry the Windows-module permissions; this capture needs defender.view so the
// Security module tab resolves at all.
const sessionWithDefender = {
  ...session,
  permissions: [...session.permissions, "defender.view"],
  globalPermissions: [...session.globalPermissions, "defender.view"],
} as typeof session;

// Microsoft Defender detected on the device but switched off for its site: the "off" module state.
const rolesOff = {
  known: true,
  reportedAt: NOW.toISOString(),
  roles: [{ name: "defender", state: "present", module: "defender", label: "Microsoft Defender", enabled: false }],
};

function answer(method: string, path: string, q: URLSearchParams): unknown {
  if (method !== "GET") return undefined;
  if (path === `/devices/${DEVICE}/roles`) return rolesOff;
  const dm = /^\/devices\/([^/]+)(\/.*)?$/.exec(path);
  if (dm && dm[1] !== "recent-connections") {
    const [, id, rest = ""] = dm;
    const d = byId(id!);
    if (!d) return undefined;
    if (rest === "") return d;
    if (rest === "/inventory") return healthInventory;
    if (rest === "/metrics") return healthHistory(q.get("range") ?? "24h");
    return undefined;
  }
  const org = /^\/organizations\/([^/]+)(\/sites)?$/.exec(path);
  if (org) return org[2] ? list(sites.filter((s) => s.organizationId === org[1])) : organizations.find((o) => o.id === org[1]);
  switch (path) {
    case "/setup":
      return { required: false, passwordMinLength: 12 };
    case "/auth/session":
      return sessionWithDefender;
    case "/auth/options":
      return { passwordResetAvailable: true, mfaRequired: true, passwordMinLength: 12, webauthn: { available: true, reason: "" } };
    case "/auth/sso":
      return { providers: [] };
    case "/organizations":
      return list(organizations);
    case "/sites":
      return list(sites);
    case "/enrollment-requests/waiting":
      return { waiting: 0 };
    case "/alerts/summary":
      return { active: 0, critical: 0, warning: 0, acknowledged: 0, devices: 0 };
    case "/alerts":
      return list(alerts.filter((a) => a.deviceId === q.get("deviceId")));
    case "/patching":
      return { configured: false };
    case "/device-tree":
      return { groups: [], counts: [] };
    case "/help-requests/count":
      return { open: 0 };
    case "/audit":
      return list(auditLog.filter((e) => e.targetId === q.get("deviceId")));
    case "/job-runs":
      return list([]);
    // The mail server section above the channels card, with nothing configured.
    case "/settings/mail-server":
      return {
        inForce: "none",
        limits: { perMinute: 30, perDay: 9000, account: { adminPerHour: 60, organizationPerDay: 500, accountBurst: 3, accountEveryMinutes: 20, resetsPerHour: 30, organizationResetsPerHour: 10 } },
        usage: { lastMinute: 0, lastDay: 0, accountLastDay: 0, adminDayLimit: 8100, otherDayLimit: 7200 },
      };
    // The platform's notification channels, with none yet.
    case "/notifications/channels":
      return { channels: [] };
    case "/notices":
      return { notices: [] };
    case "/notifications/deliveries":
      return { deliveries: [], retentionDays: 30 };
  }
  return undefined;
}

async function open(page: Page, path: string) {
  await page.addInitScript(() => window.localStorage.setItem("easyrmm.theme", "dark"));
  await page.clock.setFixedTime(NOW);
  await page.route("**/api/v1/**", (route: Route) => {
    const req = route.request();
    const url = new URL(req.url());
    const body = answer(req.method(), url.pathname.replace(/^\/api\/v1/, ""), url.searchParams);
    if (body === undefined) return route.fulfill({ status: 404, contentType: "application/json", body: JSON.stringify({ error: { code: "not_found", message: "Not in the demo data." } }) });
    return route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(body) });
  });
  await page.goto(path);
  await page.locator("main").waitFor();
  await page.waitForLoadState("networkidle");
  await page.waitForTimeout(500);
}

test.use({ viewport: { width: 1440, height: 900 }, deviceScaleFactor: 1.5, timezoneId: TIME_ZONE, locale: "en-US", colorScheme: "dark" });

test("device module off", async ({ page }) => {
  await open(page, `/devices/${DEVICE}?tab=security`);
  await page.getByText("is off for this site").first().waitFor();
  if (OUT) await page.screenshot({ path: `${OUT}/device-module-off.png`, animations: "disabled", caret: "hide" });
});

test("notification channels empty", async ({ page }) => {
  await open(page, "/settings?tab=notifications");
  await page.getByText("No notification channels").first().waitFor();
  // Frame the Channels card itself, not the mail-server form above it.
  const card = page.locator("section").filter({ has: page.getByRole("heading", { name: "Channels", level: 2 }) });
  await card.scrollIntoViewIfNeeded();
  if (OUT) await card.screenshot({ path: `${OUT}/channels-empty.png`, animations: "disabled", caret: "hide" });
});
