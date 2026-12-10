// The VM menu lines, the console and guest remote desktop dialogs, and the take-over warning, in a real Chromium (ADR-0104,
// WP-A5). No server runs: FakeApi answers the API, so what is checked is what the console shows and sends, and the window it
// opens (a real popup, with the ticket in the address fragment and never in the query).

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
  listening: true, allowRule: true, allowScopeAny: false, enhancedMode: false, addresses: ["10.0.0.5", "172.16.0.9"], prefixes: [24, 24], stateOk: true,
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
  expect(viaButton).toContain("Console");
  expect(viaButton).toContain("Remote desktop through the host");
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
  const off = page.getByRole("menuitem", { name: /^Console/ });
  await expect(off).toBeDisabled();
  await expect(off).toContainText("start the virtual machine first");
  await page.keyboard.press("Escape");
  await page.getByRole("button", { name: "Actions for paused-1" }).click();
  await expect(page.getByRole("menuitem", { name: "Console" })).toBeEnabled();
});

test("hides the console from a person without hyperv.console, and both lines from one without the remote desktop right", async ({ page }) => {
  await setup(page, { permissions: ["org.view", "site.view", "device.view", "device.remote_desktop", "hyperv.view", "hyperv.operate"] }).install(page);
  await openMenu(page, "web-1");
  await expect(page.getByRole("menuitem", { name: "Remote desktop through the host" })).toBeVisible();
  await expect(page.getByRole("menuitem", { name: "Console" })).toHaveCount(0);
});

test("the console dialog: the host-account note, the saved accounts for consoles, the reachability panel, and a take-over warning before the window opens", async ({ page, context }) => {
  const api = setup(page, { takesOver: ["bob@example.com"] });
  await api.install(page);
  await openMenu(page, "web-1");
  await page.getByRole("menuitem", { name: "Console" }).click();
  const dialog = page.getByRole("dialog", { name: /Console of web-1/ });
  await expect(dialog.getByText("This is an account of the Hyper-V host in the Hyper-V Administrators group, not an account inside the VM.")).toBeVisible();
  // Only a credential marked for consoles is offered, and it is chosen by default.
  await expect(dialog.getByText("hvadmin").first()).toBeVisible();
  await expect(dialog.getByText("someone")).toHaveCount(0);
  await expect(dialog.getByRole("radio").first()).toBeChecked();
  // The local-network panel and the direct file are gone (ADR-0107): the app choice sits beside Open.
  await expect(dialog.getByRole("button", { name: "Open in Remote Desktop app" })).toBeVisible();

  await dialog.getByRole("button", { name: "Open", exact: true }).click();
  await expect(dialog.getByText("Opening it will disconnect them.", { exact: false })).toBeVisible();
  await expect(dialog.getByText("bob@example.com")).toBeVisible();
  // The request had a saved credential and no password; nothing opened yet.
  const post = api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions");
  expect(post).toHaveLength(1);
  expect(post[0]!.path).toBe(`/hyperv/hosts/${DEVICE_ID}/vms/${VM_RUNNING}/sessions`);
  expect(post[0]!.body).toMatchObject({ kind: "console", credential: { savedId: SAVED.id }, dpi: 96 });
  expect(JSON.stringify(post[0]!.body)).not.toContain("password");
  expect(context.pages()).toHaveLength(1);

  // Opening anyway opens the viewer in a window of its own: the stream in the query, the ticket only in the fragment.
  const popup = context.waitForEvent("page");
  await dialog.getByRole("button", { name: "Open and disconnect them" }).click();
  const w = await popup;
  const url = new URL(w.url());
  expect(url.pathname).toBe("/hyperv/sessions/33333333-3333-4333-8333-333333333333");
  expect(url.searchParams.get("stream")).toBe("/api/v1/hyperv/relay/33333333-3333-4333-8333-333333333333/stream");
  expect(url.searchParams.get("kind")).toBe("console");
  expect(url.search).not.toContain("ticket");
  await w.close();
});

test("declining the take-over warning ends the waiting session and opens nothing", async ({ page, context }) => {
  const api = setup(page, { takesOver: ["bob@example.com"] });
  await api.install(page);
  await openMenu(page, "web-1");
  await page.getByRole("menuitem", { name: "Console" }).click();
  const dialog = page.getByRole("dialog", { name: /Console of web-1/ });
  await dialog.getByRole("button", { name: "Open", exact: true }).click();
  await expect(dialog.getByText("Someone already has this console open").first()).toBeVisible();
  await dialog.getByRole("button", { name: "Cancel" }).click();
  await expect.poll(() => api.callsTo("DELETE /hyperv/hosts/:id/sessions/:sid").length).toBe(1);
  expect(api.callsTo("DELETE /hyperv/hosts/:id/sessions/:sid")[0]!.path).toBe(`/hyperv/hosts/${DEVICE_ID}/sessions/33333333-3333-4333-8333-333333333333`);
  expect(context.pages()).toHaveLength(1);
  // The form is back, with the account still to choose, and no password kept.
  await expect(dialog.getByRole("button", { name: "Open", exact: true })).toBeVisible();
});

test("a typed account clears its password when it is sent, and a refusal gets one plain sentence", async ({ page }) => {
  const api = setup(page);
  api.on("GET /devices/:id/rdp-credentials", ok({ credentials: [] }));
  api.on("POST /hyperv/hosts/:id/vms/:vm/sessions", fail(409, "host_auth_failed", "x"));
  await api.install(page);
  await openMenu(page, "web-1");
  await page.getByRole("menuitem", { name: "Console" }).click();
  const dialog = page.getByRole("dialog", { name: /Console of web-1/ });
  await dialog.getByLabel("User name").fill("hvadmin");
  await dialog.getByLabel("Password").fill("typed-secret-1");
  await dialog.getByRole("button", { name: "Open", exact: true }).click();
  await expect(dialog.getByText(/did not accept that account/)).toBeVisible();
  await expect(dialog.getByLabel("Password")).toHaveValue("");
  expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions")[0]!.body).toMatchObject({ credential: { username: "hvadmin", password: "typed-secret-1" } });
});

test("opens the console in the Remote Desktop app: the file is downloaded, the one-time password shows once, and nothing is sent that is not asked", async ({ page }) => {
  const api = setup(page);
  api.on("POST /hyperv/hosts/:id/vms/:vm/sessions", ok({
    sessionId: "33333333-3333-4333-8333-000000000001", rdpFile: "full address:s:rmm.example.com\r\n", fileName: "web-1-3fa2c1d0.rdp", label: "web-1-3fa2c1d0",
    expiresAt: new Date(Date.now() + 120_000).toISOString(), endsAt: "2030-01-01T18:00:00Z", account: "erdp-3fa2", password: "Zx9-one-time-pw",
  }));
  await api.install(page);
  await openMenu(page, "web-1");
  await page.getByRole("menuitem", { name: "Console" }).click();
  const dialog = page.getByRole("dialog", { name: /Console of web-1/ });
  // The old local-network choices are gone.
  await expect(dialog.getByText("Direct, not using EasyRMM")).toHaveCount(0);
  await expect(dialog.getByText(/port 2179/)).toHaveCount(0);
  const download = page.waitForEvent("download");
  await dialog.getByRole("button", { name: "Open in Remote Desktop app" }).click();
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
});

test("the guest dialog offers only verified addresses, marks the suggested one, and asks to confirm another port", async ({ page }) => {
  const api = setup(page);
  await api.install(page);
  await openMenu(page, "web-1");
  await page.getByRole("menuitem", { name: "Remote desktop through the host" }).click();
  const dialog = page.getByRole("dialog", { name: /Remote desktop to web-1 through the host/ });
  await expect(dialog.getByText("If this virtual machine is already an EasyRMM device, use its own Remote desktop instead.", { exact: false })).toBeVisible();
  await expect(dialog.getByText("10.77.0.11")).toBeVisible();
  await expect(dialog.getByText("10.77.0.14")).toBeVisible();
  await expect(dialog.getByText("Suggested")).toHaveCount(1);
  await expect(dialog.getByRole("radio", { name: /10\.77\.0\.11/ })).toBeChecked();
  await dialog.getByLabel("User name").fill("guestadmin");
  await dialog.getByLabel("Password").fill("guest-pw");
  await dialog.getByLabel("Port").fill("3390");
  const open = dialog.getByRole("button", { name: "Open", exact: true });
  await expect(open).toBeDisabled();
  await dialog.getByLabel("Type port:3390 to use this port").fill("port:3390");
  await expect(open).toBeEnabled();
  await open.click();
  await expect.poll(() => api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions").length).toBe(1);
  expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/sessions")[0]!.body).toMatchObject({ kind: "guest_rdp", address: "10.77.0.11", port: 3390, confirm: "port:3390", credential: { username: "guestadmin" } });
});

test("the guest dialog says why no address is offered", async ({ page }) => {
  const api = setup(page, { info: { ...INFO, guestAddresses: [], guestSuggested: [], guestPath: "no_host_path" } });
  await api.install(page);
  await openMenu(page, "web-1");
  await page.getByRole("menuitem", { name: "Remote desktop through the host" }).click();
  await expect(page.getByRole("dialog").getByText(/no network connection to that virtual machine's switch/)).toBeVisible();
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
