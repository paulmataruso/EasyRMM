// Settings pages at 1440 x 900: the layout spec (docs/development/settings-layout.md) as a browser test, and the screenshots
// behind it. The API is answered from the data below; no server runs. Run with `npx vite build`, then
// `EASYRMM_SETTINGS_SHOTS=<dir> npx playwright test -c playwright.screenshots.config.ts settings-layout`.

import { test, expect, type Page, type Route } from "@playwright/test";
import { organizations, remoteAccess, session, sites, NOW } from "./demo";

const OUT = process.env.EASYRMM_SETTINGS_SHOTS;
const ago = (h: number) => new Date(NOW.getTime() - h * 3_600_000).toISOString();

const build = (os: string, arch: string) => ({
  os,
  arch,
  file: `easyrmm-agent-${os}-${arch}${os === "windows" ? ".exe" : ""}`,
  size: 12_000_000,
  sha256: "ab".repeat(32),
  version: "1.0.0-rc.35",
});
const builds = [build("windows", "amd64"), build("windows", "arm64"), build("linux", "amd64"), build("linux", "arm64")];

const agentUpdates = {
  mode: "automatic",
  maxConcurrent: 5,
  signedOnly: false,
  stored: true,
  updatedAt: ago(30),
  updatedBy: "Sam Okafor",
  version: "1.0.0-rc.35",
  builds,
  release: builds,
  signed: [],
  withheld: [],
  fleet: { current: 41, available: 3, updating: 1, failed: 1 },
};

const updater = {
  installed: true,
  held: false,
  version: "1.0.0-rc.35",
  requestsEnabled: true,
  running: "1.0.0-rc.35",
  previous: "1.0.0-rc.34",
  channel: "stable",
  updated: ago(2),
  releases: {
    checked: ago(1),
    channel: "stable",
    running: "1.0.0-rc.35",
    releases: [
      { version: "1.0.0-rc.36", kind: "release candidate", relation: "newer", verified: true, notes: "Fixes and the new Settings layout." },
      { version: "1.0.0-rc.35", kind: "release candidate", relation: "running", verified: true },
      { version: "1.0.0-rc.34", kind: "release candidate", relation: "older", verified: true },
    ],
  },
};

const logSettings = {
  set: {},
  effective: { retentionDays: 30, mode: "store", deviceDailyBytes: 52_428_800, organizationDailyBytes: 1_073_741_824, maxSizeBytes: 0, sharePercent: 0 },
  storeReady: true,
};
const logSpace = { measured: true, totalBytes: 500e9, freeBytes: 400e9, floorBytes: 20e9, storeBytes: 12e9, maxBytes: 0, stopped: false, ballast: "present", sharePastStart: false };

function answer(method: string, path: string): unknown {
  if (method !== "GET") return undefined;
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
      return { items: organizations };
    case "/sites":
      return { items: sites };
    case "/enrollment-requests/waiting":
    case "/alerts/summary":
      return path === "/alerts/summary" ? { active: 0, critical: 0, warning: 0, acknowledged: 0, devices: 0 } : { waiting: 0 };
    case "/remote-access/status":
      return remoteAccess;
    case "/settings/agent-updates":
      return agentUpdates;
    case "/updater/status":
      return updater;
    case "/updater/watchdog":
      return { available: true, lastRun: ago(1), requestsEnabled: true, settings: { restart: true, reboot: false, check: true, heartbeatConfigured: false }, readOnly: false, banner: [], events: [], heartbeat: { ok: true } };
    case "/quickassist/settings":
      return { mode: "default", defaultLifeMinutes: 60, engineDefaults: { windows: "MeshAgent", linux: "MeshAgent" } };
    case "/quickassist/branding":
      return { title: "", message: "", hasLogo: false };
    case "/settings/eventlog-files":
      return { limit: 25, max: 100 };
    case "/settings/package-search":
      return { enabled: true };
    case "/settings/logs":
      return logSettings;
    case "/logs/space":
      return logSpace;
    case "/logs/usage":
      return { items: [] };
    default:
      return undefined;
  }
}

async function open(page: Page, tab: string) {
  await page.addInitScript(() => window.localStorage.setItem("easyrmm.theme", "dark"));
  await page.clock.setFixedTime(NOW);
  await page.route("**/api/v1/**", (route: Route) => {
    const req = route.request();
    const path = new URL(req.url()).pathname.replace(/^\/api\/v1/, "");
    const body = answer(req.method(), path);
    if (body === undefined) console.log("unanswered", path);
    if (body === undefined) return route.fulfill({ status: 404, contentType: "application/json", body: JSON.stringify({ error: { code: "not_found", message: "Not in the demo data." } }) });
    return route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(body) });
  });
  await page.goto(`/settings?tab=${tab}`);
  await page.locator("main h1").waitFor();
  await page.waitForLoadState("networkidle");
  await page.waitForTimeout(400);
}

test.use({ viewport: { width: 1440, height: 900 }, timezoneId: "America/Chicago", locale: "en-US", colorScheme: "dark" });

/** The cards of a page's body: their titles and edges. */
async function cards(page: Page) {
  return page.locator("main section").evaluateAll((els) =>
    els.map((e) => {
      const r = e.getBoundingClientRect();
      return { title: e.querySelector("h2")?.textContent ?? "", top: Math.round(r.top), bottom: Math.round(r.bottom), left: Math.round(r.left), right: Math.round(r.right) };
    }),
  );
}

/** `pair`: two cards that share a row (same top and height, one gap apart). `after`: this card sits under the pair, as wide as both. */
const PAGES: { tab: string; shot: string; pair?: [string, string]; after?: string }[] = [
  { tab: "remote", shot: "remote-access", pair: ["MeshCentral", "How it works"] },
  { tab: "agent-updates", shot: "agent-updates", pair: ["Rollout", "Agents"] },
  { tab: "deployment", shot: "updates", pair: ["Releases", "This deployment"] },
  { tab: "general", shot: "general", pair: ["Quick Assist", "Quick Assist limits"] },
  { tab: "log-settings", shot: "log-settings", pair: ["Disk", "Platform"], after: "Organizations" },
];

for (const p of PAGES) {
  test(`settings ${p.tab}`, async ({ page }) => {
    await open(page, p.tab);
    if (OUT) await page.screenshot({ path: `${OUT}/${p.shot}.png`, animations: "disabled", caret: "hide" });
    // Nothing scrolls sideways.
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    if (!p.pair) return;
    const all = await cards(page);
    const [a, b] = p.pair.map((t) => all.find((c) => c.title === t));
    expect(a, p.pair[0]).toBeTruthy();
    expect(b, p.pair[1]).toBeTruthy();
    expect(a!.top).toBe(b!.top);
    if (p.tab !== "deployment") expect(a!.bottom).toBe(b!.bottom);
    expect(Math.abs(b!.left - a!.right - 20)).toBeLessThanOrEqual(1);
    if (p.after) {
      const c = all.find((x) => x.title === p.after);
      expect(c, p.after).toBeTruthy();
      expect(c!.left).toBe(a!.left);
      expect(c!.right).toBe(b!.right);
    }
  });
}
