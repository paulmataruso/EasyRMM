// Before/after capture for the taste / anti-slop visual pass: the Microsoft Defender exclusions card, whose per-row status
// marks move from bare text glyphs (✓ / ✗ / –) to the console's own line-icon set in its semantic colours (a green check,
// a red cross, a muted dash), so the list scans the way the rest of the console signals good and bad.
// Not part of the README set. Run after `npm run build` with:
//   EASYRMM_TASTE_OUT=<dir> npx playwright test -c playwright.screenshots.config.ts taste-visual
// The API is answered from demo.ts plus the Defender report below; endpoints a focused page does not need are left to 404.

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

const OUT = process.env.EASYRMM_TASTE_OUT;
const DEVICE = "d-hdg-dc01"; // HDG-DC01: Windows, with the agent.
const list = (items: unknown[]) => ({ items });

// demo.ts's super administrator does not carry the Windows-module permissions; this capture needs defender.view.
const sessionWithDefender = {
  ...session,
  permissions: [...session.permissions, "defender.view"],
  globalPermissions: [...session.globalPermissions, "defender.view"],
} as typeof session;

// Microsoft Defender detected on the device and on for its site, so the Security tab shows the exclusions panel.
const rolesOn = {
  known: true,
  reportedAt: NOW.toISOString(),
  roles: [{ name: "defender", state: "present", module: "defender", label: "Microsoft Defender", enabled: true }],
};

// A report with one of each status mark: folders that are and are not excluded, and kinds that are effective, not needed,
// and refused — so the capture shows the green check, the muted dash and the red cross together.
const defenderReport = {
  defender: {
    state: "present_not_effective",
    reason: "local exclusions are ignored (DisableLocalAdminMerge)",
    kinds: [
      { kind: "path", state: "effective" },
      { kind: "process", state: "refused", reason: "Access is denied (Tamper Protection is on)" },
      { kind: "asr", state: "not_needed", reason: "No Attack Surface Reduction rule is set." },
      { kind: "cfa", state: "effective" },
    ],
    folders: [
      { path: "C:\\ProgramData\\EasyRMM\\Agent", listed: true, ours: true },
      { path: "C:\\Program Files\\EasyRMM\\MeshAgent", listed: false, ours: false, reason: "can be changed by BUILTIN\\Users" },
    ],
  },
  defenderAt: NOW.toISOString(),
  installed: null,
};

function answer(method: string, path: string, q: URLSearchParams): unknown {
  if (method !== "GET") return undefined;
  if (path === `/devices/${DEVICE}/roles`) return rolesOn;
  if (path === `/devices/${DEVICE}/defender`) return defenderReport;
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

test("defender exclusions", async ({ page }) => {
  // The Defender exclusions card lives in the device overview (a Windows device with the agent), not behind a module tab.
  await open(page, `/devices/${DEVICE}`);
  const card = page.locator("section").filter({ has: page.getByRole("heading", { name: "Microsoft Defender exclusions", level: 2 }) });
  await card.scrollIntoViewIfNeeded();
  await card.waitFor();
  if (OUT) await card.screenshot({ path: `${OUT}/defender-exclusions.png`, animations: "disabled", caret: "hide" });
});
