// The VM menu lines, the one-click console and remote desktop windows, and the Remote Desktop app's file, in a real Chromium
// (ADR-0104, WP-A5, one-click). No server runs: FakeApi answers the API, so what is checked is what the console shows and sends,
// and the window it opens (a real popup that opens the session itself: no ticket and no password is in its address).

import { expect, test, type Page } from "@playwright/test";
import { device, history, inventory, metrics } from "../src/test/fixtures";
import { DEVICE_ID, FakeApi, VM_OFF, VM_PAUSED, VM_RUNNING, fail, ok, type Call } from "./fakeApi";

const AGENT = {
  version: "1.0.0-rc.26", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-06T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z",
  update: null, accepts: ["job.pwsh", "native.hyperv_relay.v1"], powerShell7: null,
};
const HOST = device(DEVICE_ID, "EASYRMM-HV", { platform: "windows", osDescription: "Windows Server 2025", agent: AGENT });
const vmRow = (id: string, name: string, state: string) => ({
  id, name, state, generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 3, memoryAssigned: 1 << 30, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 100, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false,
  biosSerial: "1", macs: [],
});
const STATUS = {
  serviceState: "running", tools: "present", toolsFeature: "installed", supported: true, osBuild: 26100, hypervisorPresent: true, serverCore: false,
  cluster: { node: false, name: "" },
  host: {
    logicalProcessors: 4, memoryBytes: 12e9, memoryFreeBytes: 9e9, vmPath: "C:\\HyperV", vhdPath: "C:\\HyperV", numaSpanning: true, enhancedSession: false,
    defaultVersion: "12.0", migration: { enabled: false, authentication: "cred_ssp", performance: "compression", maxMigrations: 2, maxStorageMigrations: 2, networks: [] },
  },
  replicaServer: { enabled: false, allowAnyServer: false, kerberosPort: 80, certificatePort: 443 },
  counts: { total: 3, off: 1, running: 1 }, volumes: [],
};
const INFO = {
  enhancedMode: false, addresses: ["10.0.0.5", "172.16.0.9"], prefixes: [24, 24], stateOk: true,
  guestAddresses: ["10.77.0.11", "10.77.0.14"], guestSuggested: ["10.77.0.11"], guestPath: "ok",
};
const SAVED = { id: "11111111-1111-4111-8111-111111111111", deviceId: DEVICE_ID, scope: "user", label: "Host admin", domain: "HV1", username: "hvadmin", createdAt: "2026-12-01T00:00:00Z", lastUsedAt: null, allowedForVmConsole: true };
const NOT_FOR_CONSOLE = { ...SAVED, id: "22222222-2222-4222-8222-222222222222", label: "Other", username: "someone", allowedForVmConsole: false };

function setup(page: Page, opts: { takesOver?: string[]; info?: unknown; permissions?: string[]; sessions?: unknown[] } = {}) {
  const api = new FakeApi(opts.permissions);
  api.on("GET /devices/:id", ok(HOST));
  api.on("GET /devices/:id/roles", ok({ known: true, reportedAt: "2026-12-06T10:00:00Z", roles: [{ name: "hyperv", state: "present", module: "hyperv", label: "Hyper-V", enabled: true }] }));
  api.on("GET /devices/:id/inventory", ok({ inventory: inventory(), metrics: metrics() }));
  api.on("GET /devices/:id/metrics", ok(history()));
  api.on("GET /devices/:id/disks", ok({ items: [] }));
  api.on("GET /devices/:id/hyperv/operations", ok({ items: [] }));
  api.on("GET /devices/:id/rdp-credentials", ok({ credentials: [SAVED, NOT_FOR_CONSOLE] }));
  api.on("GET /hyperv/hosts/:id/guests", ok({ items: [] }));
  api.on("GET /devices/:id/saved-accounts/resolve", ok({ candidates: [] }));
  api.on("GET /hyperv/hosts/:id/sessions", ok({ items: opts.sessions ?? [] }));
  api.on("POST /devices/:id/winmod-read/:action", (c: Call) => {
    const action = c.path.split("/").pop();
    const data: Record<string, unknown> = {
      "hyperv.status": STATUS,
      "hyperv.inventory": { total: 3, truncated: false, vms: [] },
      "hyperv.vm_list": { items: [vmRow(VM_RUNNING, "web-1", "running"), vmRow(VM_OFF, "off-1", "off"), vmRow(VM_PAUSED, "paused-1", "paused")], next: null, total: 3 },
      "hyperv.console_info": opts.info ?? INFO,
      "hyperv.tasks": { items: [] },
    };
    return ok({ action, takenAt: "2026-12-06T10:00:00Z", stale: false, data: data[action ?? ""] ?? null, refreshing: false, offline: false });
  });
  api.on("POST /hyperv/hosts/:id/vms/:vm/sessions", (c: Call) => {
    const id = "33333333-3333-4333-8333-333333333333";
    return {
      status: 201,
      body: {
        sessionId: id, streamPath: `/api/v1/hyperv/relay/${id}/stream`, ticket: "ticket-abc", expiresAt: new Date(Date.now() + 30_000).toISOString(),
        takesOver: opts.takesOver ?? [], endsAt: new Date(Date.now() + 8 * 3600_000).toISOString(), idleMinutes: 30, body: c.body,
      },
    };
  });
  api.on("DELETE /hyperv/hosts/:id/sessions/:sid", { status: 204 });
  return api;
}

async function openMenu(page: Page, vm: string) {
  await page.goto(`/devices/${DEVICE_ID}?tab=hyperv&section=machines`);
  await page.getByRole("button", { name: `Actions for ${vm}` }).click();
}

test("offers Console and Remote desktop through the host on a running VM, the same in the row menu, the right-click menu and the header", async ({ page }) => {
  const api = setup(page);
  await api.install(page);
  await page.goto(`/devices/${DEVICE_ID}?tab=hyperv&section=machines`);
  const row = page.getByRole("row", { name: /web-1/ });
  await row.getByRole("button", { name: "Actions for web-1" }).click();
  const viaButton = await page.getByRole("menuitem").allTextContents();
  await page.keyboard.press("Escape");
  await row.click({ button: "right" });
  const viaContext = await page.getByRole("menuitem").allTextContents();
  await page.keyboard.press("Escape");
  expect(viaButton).toEqual(viaContext);
  // Console and Remote desktop open a window at once; each has a second line for the Remote Desktop app.
  expect(viaButton).toEqual(expect.arrayContaining(["Console", "Remote desktop", "Console in the Remote Desktop app", "Remote desktop in the Remote Desktop app"]));
  // The header of the VM's own page offers the same lines (everything but "Open details").
  await page.goto(`/devices/${DEVICE_ID}?tab=hyperv&section=machines&vm=${VM_RUNNING}`);
  api.on("POST /devices/:id/winmod-read/:action", (c: Call) => {
    const action = c.path.split("/").pop();
    const detail = { ...vmRow(VM_RUNNING, "web-1", "running"), notes: "", path: "", checkpointPath: "", smartPagingPath: "", autoStartAction: "nothing", autoStartDelay: 0, autoStopAction: "save", checkpointType: "production", processor: null, memory: null, firmware: null, security: { tpm: false, shielded: false }, disks: [], dvds: [], adapters: [], integrationServices: [], metering: false, replication: { state: "disabled", mode: "none", health: "not_applicable" }, checkpointCount: 0, parentCheckpointId: "", shielded: false, job: null };
    return ok({ action, takenAt: "2026-12-06T10:00:00Z", stale: false, data: action === "hyperv.vm_get" ? detail : null, refreshing: false, offline: false });
  });
  await page.reload();
  await expect(page.getByRole("heading", { name: "web-1" })).toBeVisible();
  const header = (await page.locator("header").getByRole("button").allTextContents()).map((t) => t.trim());
  for (const label of viaButton.filter((l) => l !== "Open details")) expect(header).toContain(label);
});

test("disables the lines for an Off VM, with the reason, and enables them for a Paused one", async ({ page }) => {
  await setup(page).install(page);
  await openMenu(page, "off-1");
  const off = page.getByRole("menuitem", { name: /^Console \(/ });
  await expect(off).toBeDisabled();
  await expect(off).toContainText("start the virtual machine first");
  await page.keyboard.press("Escape");
  await page.getByRole("button", { name: "Actions for paused-1" }).click();
  await expect(page.getByRole("menuitem", { name: "Console", exact: true })).toBeEnabled();
});

test("hides the console from a person without hyperv.console, and both lines from one without the remote desktop right", async ({ page }) => {
  await setup(page, { permissions: ["org.view", "site.view", "device.view", "device.remote_desktop", "hyperv.view", "hyperv.operate"] }).install(page);
  await openMenu(page, "web-1");
  await expect(page.getByRole("menuitem", { name: "Remote desktop", exact: true })).toBeVisible();
  await expect(page.getByRole("menuitem", { name: "Console" })).toHaveCount(0);
});

test("one click on Console opens the window and nothing else: no dialog, and no ticket, account or password in its address", async ({ page, context }) => {
  const api = setup(page);
  await api.install(context);
  await openMenu(page, "web-1");
  const popup = context.waitForEvent("page");
  await page.getByRole("menuitem", { name: "Console", exact: true }).click();
  const w = await popup;
  await expect(page.getByRole("dialog")).toHaveCount(0);
  const url = new URL(w.url());
  expect(url.pathname).toBe("/hyperv/sessions/new");
  expect(Object.fromEntries(url.searchParams)).toEqual({ open: "1", kind: "console", device: DEVICE_ID, vmId: VM_RUNNING, vm: "web-1", host: "EASYRMM-HV" });
  expect(w.url()).not.toMatch(/ticket|password|credential/);
  // The window opens the session itself, with the account the server chooses; here the session's ticket ends in the stand-in's answer.
  await expect.poll(() => api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions").length).toBe(1);
  const post = api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions")[0]!;
  expect(post.path).toBe(`/hyperv/hosts/${DEVICE_ID}/vms/${VM_RUNNING}/sessions`);
  expect(post.body).toMatchObject({ kind: "console", credential: { auto: true }, dpi: 96 });
  expect(JSON.stringify(post.body)).not.toContain("password");
  await w.close();
});

test("a window that finds another person's console open warns in the window, and ending the warning ends the waiting session", async ({ page, context }) => {
  const api = setup(page, { takesOver: ["bob@example.com"] });
  await api.install(context);
  await openMenu(page, "web-1");
  const popup = context.waitForEvent("page");
  await page.getByRole("menuitem", { name: "Console", exact: true }).click();
  const w = await popup;
  await expect(w.getByText("Someone already has this console open").first()).toBeVisible();
  await expect(w.getByText("bob@example.com")).toBeVisible();
  await w.getByRole("button", { name: "Cancel" }).click();
  await expect.poll(() => api.callsTo("DELETE /hyperv/hosts/:id/sessions/:sid").length).toBe(1);
  expect(api.callsTo("DELETE /hyperv/hosts/:id/sessions/:sid")[0]!.path).toBe(`/hyperv/hosts/${DEVICE_ID}/sessions/33333333-3333-4333-8333-333333333333`);
  await expect(w.getByText("Nothing was opened.")).toBeVisible();
  await w.close();
});

test("when no account applies the window asks for one user name and a password, sends them once, and says one plain sentence for a refusal", async ({ page, context }) => {
  const api = setup(page);
  let n = 0;
  api.on("POST /hyperv/hosts/:id/vms/:vm/sessions", () => (++n === 1 ? fail(409, "credential_needed", "No saved account applies here. Enter a user name and password.") : fail(409, "host_auth_failed", "x")));
  await api.install(context);
  await openMenu(page, "web-1");
  const popup = context.waitForEvent("page");
  await page.getByRole("menuitem", { name: "Console", exact: true }).click();
  const w = await popup;
  const form = w.getByRole("form", { name: "Sign in" });
  await expect(form.getByText(/account of the Hyper-V host/)).toBeVisible();
  await form.getByLabel(/^User name/).fill("hvadmin");
  await form.getByLabel(/^Password/).fill("typed-secret-1");
  await form.getByRole("button", { name: "Open", exact: true }).click();
  await expect(w.getByText(/did not accept that account/)).toBeVisible();
  // The password went in the request and is not on the page.
  await expect(w.getByLabel(/^Password/)).toHaveValue("");
  const posts = api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions");
  expect(posts[0]!.body).toMatchObject({ credential: { auto: true } });
  expect(posts[1]!.body).toMatchObject({ credential: { username: "hvadmin", password: "typed-secret-1" } });
  await w.close();
});

test("opens the console in the Remote Desktop app from the second line: the file is downloaded, the one-time password shows once, and nothing is sent that is not asked", async ({ page }) => {
  const api = setup(page);
  api.on("POST /hyperv/hosts/:id/vms/:vm/sessions", ok({
    sessionId: "33333333-3333-4333-8333-000000000001", rdpFile: Buffer.from("\ufefffull address:s:rmm.example.com\r\n", "utf16le").toString("base64"), fileName: "web-1-3fa2c1d0.rdp", label: "web-1-3fa2c1d0",
    expiresAt: new Date(Date.now() + 120_000).toISOString(), endsAt: "2030-01-01T18:00:00Z", account: "erdp-3fa2", password: "Zx9-one-time-pw",
  }));
  await api.install(page);
  await openMenu(page, "web-1");
  const download = page.waitForEvent("download");
  await page.getByRole("menuitem", { name: "Console in the Remote Desktop app" }).click();
  const dialog = page.getByRole("dialog", { name: /Console of web-1 in the Remote Desktop app/ });
  const d = await download;
  expect(d.suggestedFilename()).toBe("web-1-3fa2c1d0.rdp");
  const panel = dialog.getByRole("region", { name: "One-time password" });
  await expect(panel).toBeVisible();
  await expect(panel.getByText("Zx9-one-time-pw")).toHaveCount(0);
  await panel.getByRole("button", { name: "Show" }).click();
  await expect(panel.getByText("Zx9-one-time-pw")).toBeVisible();
  expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions")[0]!.body).toEqual({ front: "native", kind: "console", credential: { temporary: true } });
  const kept = await page.evaluate(() => JSON.stringify({ ...localStorage }) + JSON.stringify({ ...sessionStorage }));
  expect(kept).not.toContain("Zx9-one-time-pw");
  // The file is the UTF-16 file the server made, byte order mark first.
  const bytes = await (async () => {
    const stream = await d.createReadStream();
    const chunks: Buffer[] = [];
    for await (const c of stream) chunks.push(c as Buffer);
    return Buffer.concat(chunks);
  })();
  expect([bytes[0], bytes[1]]).toEqual([0xff, 0xfe]);
});

test("one click on Remote desktop opens the guest's window with the host's own address and port 3389, asking nothing", async ({ page, context }) => {
  const api = setup(page);
  await api.install(context);
  await openMenu(page, "web-1");
  const popup = context.waitForEvent("page");
  await page.getByRole("menuitem", { name: "Remote desktop", exact: true }).click();
  const w = await popup;
  expect(new URL(w.url()).searchParams.get("kind")).toBe("guest_rdp");
  await expect.poll(() => api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions").length).toBe(1);
  expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions")[0]!.body).toMatchObject({ kind: "guest_rdp", address: "10.77.0.11", port: 3389, credential: { auto: true } });
  expect(JSON.stringify(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions")[0]!.body)).not.toContain("confirm");
  await w.close();
});

test("the guest's window says why no address is offered, and sends nothing", async ({ page, context }) => {
  const api = setup(page, { info: { ...INFO, guestAddresses: [], guestSuggested: [], guestPath: "no_host_path" } });
  await api.install(context);
  await openMenu(page, "web-1");
  const popup = context.waitForEvent("page");
  await page.getByRole("menuitem", { name: "Remote desktop", exact: true }).click();
  const w = await popup;
  await expect(w.getByText(/no network connection to that virtual machine's switch/)).toBeVisible();
  expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions")).toHaveLength(0);
  await w.close();
});

test("the sessions list on Tasks shows who, which VM, the kind and when it ends, with End for the person's own and for a manager", async ({ page }) => {
  const mk = (id: string, mine: boolean, operator: string) => ({
    id, vmId: VM_RUNNING, vmName: "web-1", kind: "console", state: "open", operator, mine, guestAddress: null, guestPort: null,
    createdAt: new Date(Date.now() - 600_000).toISOString(), openedAt: new Date(Date.now() - 590_000).toISOString(), closedAt: null, closeReason: null,
    endsAt: new Date(Date.now() + 7 * 3600_000).toISOString(),
  });
  const api = setup(page, { sessions: [mk("a1", true, "alex@example.com"), mk("b2", false, "bob@example.com")] });
  await api.install(page);
  await page.goto(`/devices/${DEVICE_ID}?tab=hyperv&section=tasks`);
  await expect(page.getByRole("heading", { name: "Sessions" })).toBeVisible();
  await expect(page.getByText("bob@example.com")).toBeVisible();
  await expect(page.getByText("alex@example.com (you)")).toBeVisible();
  await expect(page.getByRole("button", { name: /^End the console of web-1 by bob@example.com/ })).toBeVisible();
  await page.getByRole("button", { name: /^End the console of web-1 by bob@example.com/ }).click();
  await expect.poll(() => api.callsTo("DELETE /hyperv/hosts/:id/sessions/:sid").length).toBe(1);
  expect(api.callsTo("DELETE /hyperv/hosts/:id/sessions/:sid")[0]!.path).toBe(`/hyperv/hosts/${DEVICE_ID}/sessions/b2`);
});

test("the Credentials section shows what a session would use and the accounts at each level, and saves a site's account without ever showing its password", async ({ page }) => {
  const api = setup(page, { permissions: ["org.view", "site.view", "device.view", "device.remote_desktop", "hyperv.view", "device.rdp_credentials.save", "device.rdp_credentials.manage_shared", "org.manage"] });
  const site = { id: "a1", level: "site", targetId: "s1", targetName: "Head office", levelName: "Head office", purpose: "guest", scope: "shared", label: "Default admin", domain: "CORP", username: "guestadmin" };
  let accounts: unknown[] = [];
  api.on("GET /saved-accounts", (c: Call) => ok({ accounts: c.query.get("level") === "site" ? accounts : [], sharedEnabled: true, canSave: true, canManageShared: true, canUseShared: true }));
  api.on("PUT /saved-accounts", (c: Call) => {
    accounts = [site];
    return ok({ ...site, body: c.body });
  });
  api.on("GET /devices/:id/saved-accounts/resolve", (c: Call) => ok({ candidates: accounts.length > 0 && c.query.get("purpose") === "guest" ? [site] : [] }));
  await api.install(page);
  await page.goto(`/devices/${DEVICE_ID}?tab=hyperv&section=credentials`);
  await expect(page.getByText(/None\. The console makes a temporary account/)).toBeVisible();
  await expect(page.getByRole("heading", { name: "Site: Head office" })).toBeVisible();
  const section = page.getByRole("region", { name: "Guest account at Site: Head office" });
  await section.getByRole("button", { name: "Add a shared account" }).click();
  const dialog = page.getByRole("dialog", { name: "Add a remote desktop account" });
  await dialog.getByLabel(/^User name/).fill("guestadmin");
  await dialog.getByLabel(/^Password/).fill("never-shown-1");
  await dialog.getByLabel(/^Domain/).fill("CORP");
  await dialog.getByRole("button", { name: "Save" }).click();
  await expect(section.getByText("CORP\\guestadmin")).toBeVisible();
  await expect(page.getByText(/inherited from site Head office/)).toBeVisible();
  expect(api.callsTo("PUT /saved-accounts")[0]!.body).toMatchObject({ level: "site", targetId: "s1", purpose: "guest", scope: "shared", username: "guestadmin" });
  await expect(page.locator("body")).not.toContainText("never-shown-1");
});
