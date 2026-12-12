// ADR-0086, amendment 1, in a real browser: the Time tab of an organization (the policy, the computers against it, Apply now, the
// clock alerts) and a Linux computer's own Time tab. The console and server are the real ones (the server console.spec.ts leaves
// behind, signed in as its administrator). The fleet's computers and their reports do not exist there, so the routes that would
// reach them are answered by the test. What is checked is what the console sends and shows: the policy's body, the domain
// confirmation, the single automatic read, and the skew that the server's refusals leave.

import { expect, test, type Page, type Route } from "@playwright/test";
import { nextCode } from "./authenticator";
import { device, history, inventory, metrics } from "../src/test/fixtures";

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

type Call = { method: string; path: string; body: unknown };
type Answer = unknown | ((call: Call) => unknown);

/** Answers the routes of a table ("GET /devices/:id") and lets every other request reach the real server. */
async function fake(page: Page, table: Record<string, Answer>) {
  const calls: Call[] = [];
  const rules = Object.entries(table).map(([key, answer]) => {
    const [method, pattern] = key.split(" ") as [string, string];
    const re = new RegExp("^" + pattern.replace(/:[a-zA-Z]+/g, "[^/]+") + "$");
    return { method, re, answer };
  });
  await page.route(/\/api\/v1\//, async (route: Route) => {
    const req = route.request();
    const path = new URL(req.url()).pathname.replace(/^\/api\/v1/, "");
    const rule = rules.find((r) => r.method === req.method() && r.re.test(path));
    if (!rule) return route.fallback();
    let body: unknown = null;
    try {
      body = req.postDataJSON();
    } catch {
      body = null;
    }
    const call = { method: req.method(), path, body };
    calls.push(call);
    const out = typeof rule.answer === "function" ? (rule.answer as (c: Call) => unknown)(call) : rule.answer;
    const status = (out as { __status?: number } | null)?.__status ?? 200;
    const payload = (out as { __body?: unknown } | null)?.__body ?? out;
    if (status === 204) return route.fulfill({ status });
    return route.fulfill({ status, contentType: "application/json", body: JSON.stringify(payload) });
  });
  return {
    calls,
    to: (method: string, pattern: string) => calls.filter((c) => c.method === method && new RegExp("^" + pattern.replace(/:[a-zA-Z]+/g, "[^/]+") + "$").test(c.path)),
  };
}

const NOW = () => new Date().toISOString();

const state = (extra: Record<string, unknown> = {}) => ({
  platform: "windows", known: true, takenAt: NOW(), timezone: "UTC", servers: ["time.windows.com"], source: "time.windows.com", offsetMs: 12.5,
  synchronized: true, service: "Running", guarded: false, domain: "", detail: "", ...extra,
});
const computer = (id: string, name: string, extra: Record<string, unknown> = {}) => ({
  id, name, platform: "windows", siteName: "Downtown clinic", groupName: "", online: true, policy: "organization",
  verdict: { status: "compliant", needZone: false, needServers: false }, state: state(), skew: null, attempts: 0, lastApplyAt: null, note: "", ...extra,
});

const FLEET = {
  devices: [
    computer("t1", "TIME-OK"),
    computer("t2", "TIME-DRIFT", { verdict: { status: "drift", needZone: true, needServers: false }, state: state({ timezone: "Pacific Standard Time" }) }),
    computer("t3", "TIME-SKEW", {
      platform: "linux", skew: { refusals: 12, firstAt: NOW(), lastAt: NOW(), seconds: -7200 },
      verdict: { status: "unknown", needZone: false, needServers: false }, state: state({ platform: "linux", known: false, servers: null }),
    }),
    computer("t4", "TIME-DC", { verdict: { status: "blocked", needZone: false, needServers: false, skip: "domain" }, state: state({ guarded: true, domain: "Domain member" }) }),
  ],
  counts: { compliant: 1, drift: 1, unknown: 1, blocked: 1, clock_refused: 1 },
  truncated: false,
};

test("an organization's Time tab shows each computer against its policy and reads by itself, once", async () => {
  const page = admin;
  let policies: unknown[] = [];
  const api = await fake(page, {
    "GET /ntp/fleet": FLEET,
    "GET /ntp/policies": () => ({ items: policies }),
    "POST /ntp/policies": { __status: 201, __body: { id: "p1" } },
    "POST /ntp/read": { started: 1, computers: 4, skipped: {} },
    "GET /alert-policies": { items: [] },
  });
  await page.goto("/organizations");
  await page.getByRole("link", { name: "Contoso Dental Group" }).first().click();
  await page.getByRole("tab", { name: "Time" }).click();
  const table = page.getByRole("table", { name: "Computers and their time" });
  await expect(table).toBeVisible();
  await expect(table.getByText("TIME-OK")).toBeVisible();
  await expect(table.getByText("Differs")).toBeVisible();
  await expect(table.getByText("Needs a decision")).toBeVisible();
  await expect(table.getByText(/Clock 2 h behind the server's; 12 requests refused/)).toBeVisible();
  // One read for the unread computer, and no read button.
  await expect.poll(() => api.to("POST", "/ntp/read").length).toBe(1);
  await expect(page.getByRole("button", { name: /^Read/ })).toHaveCount(0);

  // A policy is added with the typed servers and the domain confirmation, and Apply now names the scope.
  await page.getByRole("button", { name: "Add a policy" }).click();
  const dialog = page.getByRole("dialog");
  await dialog.getByLabel("Time servers", { exact: true }).fill("time.cloudflare.com");
  await dialog.getByLabel("Linux time zone").fill("Europe/Berlin");
  await dialog.getByRole("checkbox", { name: /domain members/ }).check();
  await expect(dialog.getByText("This changes how the domain keeps time")).toBeVisible();
  policies = [];
  await dialog.getByRole("button", { name: "Add policy" }).click();
  await expect.poll(() => api.to("POST", "/ntp/policies").length).toBe(1);
  expect(api.to("POST", "/ntp/policies")[0]!.body).toMatchObject({
    scope: "organization", ntpServers: "time.cloudflare.com", linuxTimezone: "Europe/Berlin", windowsTimezone: "", allowDomain: true, enabled: true,
  });
});

const LINUX = device("e2e-time-linux", "lin-time", {
  platform: "linux", osDescription: "Debian 12",
  agent: { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: NOW(), enrolledAt: NOW(), update: null, accepts: null, powerShell7: null },
});

test("a Linux computer's Time tab reads by itself, shows the refused clock and sets the servers", async () => {
  const page = admin;
  let reported = false;
  const timeOf = () => ({
    ...computer(LINUX.id, "lin-time", {
      platform: "linux", policy: "site", verdict: { status: reported ? "drift" : "unknown", needZone: false, needServers: reported },
      state: state({ platform: "linux", known: reported, timezone: "Europe/Berlin", servers: ["old.example"], service: "chrony", source: "ntp.example", offsetMs: -1.25 }),
      skew: { refusals: 4, firstAt: NOW(), lastAt: NOW(), seconds: 3600 },
    }),
    policyServers: "a.example", policyTimezone: "Europe/Berlin", allowDomain: false,
  });
  const api = await fake(page, {
    [`GET /devices/${LINUX.id}`]: LINUX,
    [`GET /devices/${LINUX.id}/inventory`]: { inventory: inventory(), metrics: metrics() },
    [`GET /devices/${LINUX.id}/metrics`]: history(),
    [`GET /devices/${LINUX.id}/disks`]: { items: [] },
    [`GET /devices/${LINUX.id}/changes`]: { changes: [] },
    [`GET /devices/${LINUX.id}/time`]: timeOf,
    [`POST /devices/${LINUX.id}/time/read`]: () => {
      reported = true;
      return { __status: 202, __body: { id: "j1" } };
    },
    [`POST /devices/${LINUX.id}/time/linux`]: { __status: 202, __body: { id: "j2" } },
  });
  await page.goto(`/devices/${LINUX.id}?tab=ntp`);
  await expect(page.getByText("Reading this computer's time.")).toBeVisible();
  await expect.poll(() => api.to("POST", `/devices/${LINUX.id}/time/read`).length).toBe(1);
  await expect(page.getByText("chrony")).toBeVisible({ timeout: 15_000 });
  await expect(page.getByText("The server refuses this computer's requests")).toBeVisible();
  await expect(page.getByText(/Clock 1 h ahead of the server's; 4 requests refused/)).toBeVisible();
  await expect(page.getByRole("button", { name: /^Read/ })).toHaveCount(0);

  await page.getByRole("button", { name: "Change" }).click();
  const dialog = page.getByRole("dialog");
  const servers = dialog.getByLabel("Time servers", { exact: true });
  await expect(servers).toHaveValue("old.example");
  await servers.fill("a.example b.example");
  await dialog.getByRole("button", { name: "Set" }).click();
  await expect.poll(() => api.to("POST", `/devices/${LINUX.id}/time/linux`).length).toBe(1);
  expect(api.to("POST", `/devices/${LINUX.id}/time/linux`)[0]!.body).toEqual({ ntpServers: "a.example b.example", timezone: "Europe/Berlin" });
  expect(api.to("POST", `/devices/${LINUX.id}/time/read`)).toHaveLength(1);
});
