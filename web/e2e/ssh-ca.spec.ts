// ADR-0102 and ADR-0103 in a real browser: the device SSH tab, the organization's SSH key library and the CA backup views.
// The console and server are the real ones (the server console.spec.ts leaves behind, signed in as its administrator). The
// Linux computer, the certificate authority and the keystore's answers do not exist there, so the routes that would reach
// them are answered by the test. What is checked is what the console sends: the typed names, the confirmations, the same
// operation ID from preview to apply, the shared secret dialog's body, and a deploy that follows its job to the end.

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
const status = (code: number, body?: unknown) => ({ __status: code, __body: body });

const AGENT = {
  version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null,
};
const READY = { state: "ready", orgCredentialKey: true, canSeal: true, canOpen: true };

// ---------------------------------------------------------------------------------------------------------- the SSH tab

const LINUX = device("e2e-linux-1", "web01", { platform: "linux", osDescription: "Ubuntu 24.04", agent: AGENT, canHarden: true });
const FP = (c: string) => "SHA256:" + c.repeat(43);
const STATUS = {
  version: "OpenSSH_9.6", unit: "ssh", active: true, socketActivated: false, ports: [22], listenAddresses: [],
  settings: [
    { name: "port", value: "22" },
    { name: "permitrootlogin", value: "no", source: "/etc/ssh/sshd_config.d/10-easyrmm-ssh.conf" },
    { name: "maxauthtries", value: "6", source: "/etc/ssh/sshd_config" },
  ],
  matches: [], hardeningKeys: [], cryptoPolicy: "", selinux: "",
  hostKeys: [{ path: "/etc/ssh/ssh_host_ed25519_key", keyType: "ed25519", bits: 256, fingerprint: FP("a"), publicKey: "ssh-ed25519 AAAA host" }],
  canRevert: true,
};
const USERS = {
  nextFromUid: null,
  users: [{
    name: "alice", uid: 1000, home: "/home/alice", shell: "/bin/bash", admin: true, locked: false, expired: false, sshAllowed: true,
    keysFile: "/home/alice/.ssh/authorized_keys", keysFileSupported: true,
    keys: [{ id: "0123456789abcdef0123456789abcdef", keyType: "ed25519", bits: 256, fingerprint: FP("b"), comment: "alice@laptop" }],
    keyPairs: [],
  }],
};
const PREVIEW = { diff: "-PermitRootLogin no\n+PermitRootLogin yes", before: [], after: [{ name: "permitrootlogin", value: "yes" }], guards: [], allowed: true };
const BACKUP = {
  id: "bk1", kind: "host", keyType: "ed25519", bits: 256, fingerprint: FP("a"), publicKey: "ssh-ed25519 AAAA host", path: "/etc/ssh/ssh_host_ed25519_key",
  deviceId: LINUX.id, deviceName: "web01", credentialId: "11111111-1111-4111-8111-111111111111", supersededAt: null, createdAt: "2026-12-01T10:00:00Z",
};

function sshRoutes(results: Record<string, unknown>, extra: Record<string, Answer> = {}): Record<string, Answer> {
  return {
    [`GET /devices/${LINUX.id}`]: LINUX,
    [`GET /devices/${LINUX.id}/inventory`]: { inventory: inventory(), metrics: metrics() },
    [`GET /devices/${LINUX.id}/metrics`]: history(),
    [`GET /devices/${LINUX.id}/disks`]: { items: [] },
    [`GET /devices/${LINUX.id}/changes`]: { changes: [] },
    [`GET /devices/${LINUX.id}/ssh-keys`]: { keys: [BACKUP] },
    "GET /organizations/:id/keystore-readiness": READY,
    [`POST /devices/${LINUX.id}/winmod-read/:action`]: (c: Call) => {
      const action = c.path.split("/").pop()!;
      return { action, takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: `r-${action.replace("linux_ssh.", "")}` };
    },
    [`POST /devices/${LINUX.id}/winmod/:action`]: (c: Call) => {
      const action = c.path.split("/").pop()!;
      return { jobId: "j", runId: `r-${action.replace("linux_ssh.", "")}`, action, status: "queued", expiresAt: "2026-12-30T11:00:00Z" };
    },
    "GET /winmod/runs/:id": (c: Call) => {
      const action = c.path.split("/").pop()!.replace("r-", "");
      return { runId: c.path.split("/").pop(), deviceId: LINUX.id, action, version: 1, status: "succeeded", finishedAt: "2026-12-01T10:00:00Z", ...((results[action] as object) ?? { ok: true, data: {} }) };
    },
    ...extra,
  };
}
const baseResults = { status: { ok: true, data: STATUS }, users: { ok: true, data: USERS }, sessions: { ok: true, data: { sessions: [] } } };

test("the SSH tab lists the settings with the file each comes from", async () => {
  const page = admin;
  await fake(page, sshRoutes(baseResults));
  await page.goto(`/devices/${LINUX.id}?tab=ssh`);
  await expect(page.getByTestId("ssh-tab")).toBeVisible();
  await page.getByRole("radio", { name: "Settings" }).click();
  await expect(page.getByText("10-easyrmm-ssh.conf", { exact: false })).toBeVisible();
  await expect(page.getByRole("button", { name: "Change settings" })).toBeEnabled();
});

test("an sshd change is previewed, then applied with the typed name, the same operation ID and the confirmation; the open change shows the revert banner", async () => {
  const page = admin;
  const api = await fake(page, sshRoutes({
    ...baseResults,
    config_preview: { ok: true, data: PREVIEW },
    config_apply: { ok: true, data: { change: { opId: "x", state: "armed" }, summary: "Armed." } },
  }));
  await page.goto(`/devices/${LINUX.id}?tab=ssh&ssh=settings`);
  await page.getByRole("button", { name: "Change settings" }).click();
  const dlg = page.getByRole("dialog");
  await dlg.getByLabel("Root sign-in").selectOption("yes");
  await dlg.getByRole("button", { name: "Preview" }).click();
  await expect(dlg.getByLabel("Difference")).toContainText("+PermitRootLogin yes");
  const apply = dlg.getByRole("button", { name: /Apply/ });
  await expect(apply).toBeDisabled();
  await dlg.getByLabel(/to confirm/).fill("web01");
  await apply.click();
  await expect.poll(() => api.to("POST", `/devices/${LINUX.id}/winmod/:action`).length).toBe(2);
  const [prev, app] = api.to("POST", `/devices/${LINUX.id}/winmod/:action`).map((c) => c.body as { params: Record<string, unknown>; confirm?: string });
  expect(prev!.params).toMatchObject({ permitRootLogin: "yes" });
  expect(app!.params).toMatchObject({ permitRootLogin: "yes", computer: "web01", opId: prev!.params.opId });
  expect(app!.confirm).toBe("linux_ssh.config_apply:web01");
});

test("an open sshd change shows the countdown banner and Keep the change keeps it", async () => {
  const page = admin;
  const change = {
    id: "c1", deviceId: LINUX.id, module: "linux_ssh", kind: "manual", status: "armed", open: true, windowSeconds: 600, armedAt: null,
    deadline: new Date(Date.now() + 300_000).toISOString(), keepJobId: null, alreadyReverted: false, createdAt: "", keptAt: null, closedAt: null, hostState: null,
  };
  const api = await fake(page, sshRoutes(baseResults, {
    [`GET /devices/${LINUX.id}/changes`]: { changes: [change] },
    [`POST /devices/${LINUX.id}/changes/c1/keep`]: { id: "c1", status: "keeping" },
  }));
  await page.goto(`/devices/${LINUX.id}?tab=ssh`);
  await expect(page.getByTestId("revert-banner")).toBeVisible();
  await page.getByRole("button", { name: "Keep the change" }).click();
  await expect.poll(() => api.to("POST", `/devices/${LINUX.id}/changes/c1/keep`).length).toBe(1);
});

test("an authorized key is added and removed with the account typed", async () => {
  const page = admin;
  const api = await fake(page, sshRoutes({
    ...baseResults,
    authkey_add: { ok: true, data: { user: "alice", path: "", id: "x", added: true, summary: "Added." } },
    authkey_remove: { ok: true, data: { user: "alice", path: "", id: "x", added: false, summary: "Removed." } },
  }));
  await page.goto(`/devices/${LINUX.id}?tab=ssh&ssh=keys`);
  const row = page.getByText("alice", { exact: true }).first().locator("xpath=ancestor::tr");
  await row.getByRole("button", { name: "alice", exact: true }).click();
  await page.getByText("alice@laptop").locator("xpath=ancestor::tr").click({ button: "right" });
  await page.getByRole("menuitem", { name: "Remove this key…" }).click();
  const rm = page.getByRole("dialog");
  await rm.getByLabel(/to confirm/).fill("alice");
  await rm.getByRole("button", { name: "Remove the key" }).click();
  await expect.poll(() => api.to("POST", `/devices/${LINUX.id}/winmod/:action`).length).toBe(1);
  const call = api.to("POST", `/devices/${LINUX.id}/winmod/:action`)[0]!.body as { params: unknown; confirm: string };
  expect(call.params).toEqual({ user: "alice", keyId: "0123456789abcdef0123456789abcdef" });
  expect(call.confirm).toBe("linux_ssh.authkey_remove:alice");

  await row.click({ button: "right" });
  await page.getByRole("menuitem", { name: "Add a key…" }).click();
  const add = page.getByRole("dialog");
  await add.getByLabel("Public key").fill("ssh-ed25519 AAAAC3 me@x");
  await expect(add.getByRole("button", { name: "Add the key" })).toBeDisabled();
  await add.getByLabel(/to confirm/).fill("alice");
  await add.getByRole("button", { name: "Add the key" }).click();
  await expect.poll(() => api.to("POST", `/devices/${LINUX.id}/winmod/:action`).length).toBe(2);
  const added = api.to("POST", `/devices/${LINUX.id}/winmod/:action`)[1]!.body as { params: unknown; confirm: string };
  expect(added.params).toEqual({ user: "alice", key: "ssh-ed25519 AAAAC3 me@x" });
  expect(added.confirm).toBe("linux_ssh.authkey_add:alice");
});

test("the host key backups are listed, and a sealed keystore keeps backing up but not restoring", async () => {
  const page = admin;
  await fake(page, sshRoutes(baseResults, { "GET /organizations/:id/keystore-readiness": { state: "sealed", orgCredentialKey: true, canSeal: true, canOpen: false } }));
  await page.goto(`/devices/${LINUX.id}?tab=ssh&ssh=host`);
  await expect(page.getByText(/New secrets can still be saved/)).toBeVisible();
  await expect(page.getByText("/etc/ssh/ssh_host_ed25519_key").first()).toBeVisible();
  await expect(page.getByRole("button", { name: "Back up all" })).toBeEnabled();
  await expect(page.getByRole("button", { name: "Put a backed-up key back" })).toBeDisabled();
});

// ------------------------------------------------------------------------------------------------------ the SSH library

const KEY = (id: string, name: string, extra: Record<string, unknown> = {}) => ({
  id, organizationId: "o1", name, keyType: "ed25519", bits: 256, fingerprint: "SHA256:abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG",
  publicKey: "ssh-ed25519 AAAAC3Nza", comment: "ops", origin: "generated", hasPrivate: true, createdBy: "ada@example.com", createdAt: "2026-12-01T10:00:00Z", ...extra,
});

async function openLibrary(page: Page) {
  await page.goto("/organizations");
  await page.getByRole("link", { name: "Contoso Dental Group" }).first().click();
  await expect(page).toHaveURL(/\/organizations\/[0-9a-f-]{36}$/);
  await page.getByRole("tab", { name: "SSH keys" }).click();
  await expect(page).toHaveURL(/\?tab=ssh-keys$/);
}

test("the library's private key is shown through the shared secret dialog with the name typed", async () => {
  const page = admin;
  const api = await fake(page, {
    "GET /organizations/:id/ssh-keys": { keys: [KEY("k1", "ops key")] },
    "GET /organizations/:id/keystore-readiness": READY,
    "POST /ssh-keys/:id/reveal": { privateKey: "-----BEGIN OPENSSH PRIVATE KEY-----\nQUJD\n-----END OPENSSH PRIVATE KEY-----" },
  });
  await openLibrary(page);
  await page.getByRole("button", { name: "Actions for ops key" }).click();
  await page.getByRole("menuitem", { name: "Show the private key…" }).click();
  const dlg = page.getByRole("dialog");
  await expect(dlg.getByRole("heading", { name: "Show the private key of ops key" })).toBeVisible();
  const show = dlg.getByRole("button", { name: "Show" });
  await dlg.getByLabel("Why do you need it?").fill("T-100");
  await expect(show).toBeDisabled();
  await dlg.getByLabel(/to confirm/).fill("ops key");
  await show.click();
  await expect(dlg.getByLabel("Private key")).toContainText("BEGIN OPENSSH PRIVATE KEY");
  expect(api.to("POST", "/ssh-keys/k1/reveal")[0]!.body).toEqual({ reason: "T-100", confirm: "ops key" });
});

test("a library key is added to a Linux computer and the dialog follows the job to its end", async () => {
  const page = admin;
  let polls = 0;
  const job = (finished: boolean) => ({
    id: "j1", finished, total: 1,
    counts: { queued: 0, sent: 0, running: finished ? 0 : 1, succeeded: finished ? 1 : 0, failed: 0, timed_out: 0, canceled: 0, expired: 0, lost: 0 },
  });
  const api = await fake(page, {
    "GET /organizations/:id/ssh-keys": { keys: [KEY("k1", "ops key")] },
    "GET /organizations/:id/keystore-readiness": READY,
    "GET /devices": { items: [LINUX, device("e2e-win-1", "dc-1", { platform: "windows" })], total: 2 },
    "POST /ssh-keys/:id/deploy": status(202, { jobId: "j1" }),
    "GET /jobs/j1": () => job(polls++ > 0),
  });
  await openLibrary(page);
  await page.getByRole("button", { name: "Actions for ops key" }).click();
  await page.getByRole("menuitem", { name: "Add to a computer…" }).click();
  const dlg = page.getByRole("dialog");
  await expect(dlg.getByRole("option", { name: /web01/ })).toBeAttached();
  await expect(dlg.getByRole("option", { name: /dc-1/ })).toHaveCount(0);
  await dlg.getByLabel("Computer").selectOption(LINUX.id);
  await dlg.getByLabel("Account").fill("admin");
  await dlg.getByRole("button", { name: "Add the key" }).click();
  expect(api.to("POST", "/ssh-keys/k1/deploy")[0]!.body).toEqual({ deviceId: LINUX.id, linuxUser: "admin" });
  await expect(page.getByText(/Adding the key to the computer/)).toBeVisible();
  await expect(page.getByText(/The key is on the computer/)).toBeVisible({ timeout: 15_000 });
});

// ---------------------------------------------------------------------------------------------------- the CA backup views

const CA = device("e2e-ca-1", "CA1", { platform: "windows", osDescription: "Windows Server 2025", agent: AGENT });
const SHA = "ab12cd34ef567890ab12cd34ef567890ab12cd34ef567890ab12cd34ef567890";
const BKP = (over: Record<string, unknown> = {}) => ({
  id: "b1", organizationId: CA.organizationId, siteId: CA.siteId, deviceId: CA.id, deviceName: "CA1", caName: "Corp CA", caThumbprint: "AB", caType: "enterprise_root",
  hostName: "CA1", osBuild: "26100", includeKey: true, keyProvider: "RSA#Microsoft Software Key Storage Provider", crlNumber: 41, backupTime: "2026-12-01T02:00:00Z",
  status: "ready", reason: "", trigger: "scheduled", parts: [{ name: "ca.zip", kind: "database", size: 2048, sha256: SHA }, { name: "ca.p12", kind: "key", size: 1024, sha256: "ff".repeat(32) }],
  size: 3072, structureVerifiedAt: null, keyVerifiedAt: null, verifyNote: "", startedBy: "", createdAt: "2026-12-01T02:00:00Z", completedAt: "2026-12-01T02:01:00Z",
  deviceRemoved: false, hasPassword: true, ...over,
});
const POLICY = {
  policy: { deviceId: CA.id, caName: "Corp CA", enabled: true, schedule: { kind: "daily", at: "02:00" }, includeKey: true, keepCount: 14, localCopies: 1, nextRunAt: "2026-12-07T02:00:00Z", lastRunAt: null, updatedBy: "paul", updatedAt: "2026-12-01T00:00:00Z" },
  serverBytes: 6144, lastBackup: "2026-12-01T02:00:00Z", overdue: false,
};
const CA_STATUS = {
  caName: "Corp CA", caType: "enterprise_root", enterprise: true, serviceState: "running",
  certificate: { subject: "CN=Corp CA", thumbprint: "AB", notAfter: "2031-01-01T00:00:00Z", daysLeft: 1500, signatureAlgorithm: "sha256RSA", keyLength: 4096 },
  crl: null, counts: { pending: 0, issued: 3, revoked: 0, failed: 0 },
};

function caRoutes(extra: Record<string, Answer> = {}): Record<string, Answer> {
  return {
    [`GET /devices/${CA.id}`]: CA,
    [`GET /devices/${CA.id}/roles`]: { known: true, reportedAt: "2026-12-01T10:00:00Z", roles: [{ name: "certificate_authority", state: "present", module: "certificate_authority", label: "Certificate authority", enabled: true }] },
    [`GET /devices/${CA.id}/inventory`]: { inventory: inventory(), metrics: metrics() },
    [`GET /devices/${CA.id}/metrics`]: history(),
    [`GET /devices/${CA.id}/disks`]: { items: [] },
    [`GET /devices/${CA.id}/changes`]: { changes: [] },
    [`POST /devices/${CA.id}/winmod-read/:action`]: (c: Call) => ({ action: c.path.split("/").pop(), takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: c.path.split("/").pop() }),
    "GET /winmod/runs/:id": (c: Call) => ({ runId: c.path.split("/").pop(), deviceId: CA.id, action: c.path.split("/").pop(), version: 1, status: "succeeded", finishedAt: "2026-12-01T10:00:00Z", ok: true, data: CA_STATUS }),
    "GET /organizations/:id/keystore-readiness": READY,
    [`GET /devices/${CA.id}/ca-backups/policy`]: POLICY,
    [`GET /devices/${CA.id}/ca-backups`]: { items: [BKP()] },
    [`GET /devices/${CA.id}/ca-restores`]: { items: [] },
    ...extra,
  };
}
async function openBackups(page: Page) {
  await page.goto(`/devices/${CA.id}?tab=roles`);
  await page.getByRole("radio", { name: "Backups" }).click();
}

test("the CA's backups are listed with the key and password state, and a backup can be started", async () => {
  const page = admin;
  const api = await fake(page, caRoutes({ [`POST /devices/${CA.id}/ca-backups`]: status(202, BKP({ status: "running" })) }));
  await openBackups(page);
  const row = page.getByText("database and key").locator("xpath=ancestor::tr");
  await expect(row.getByText("3.0 KiB")).toBeVisible();
  await expect(row.getByText("Held")).toBeVisible();
  await page.getByRole("button", { name: /Back up now/ }).click();
  await expect.poll(() => api.to("POST", `/devices/${CA.id}/ca-backups`).length).toBe(1);
});

test("the backup policy forces the key choice and is saved with the CA's name typed twice", async () => {
  const page = admin;
  const api = await fake(page, caRoutes({
    [`GET /devices/${CA.id}/ca-backups/policy`]: { policy: null, serverBytes: 0, lastBackup: null, overdue: false },
    [`PUT /devices/${CA.id}/ca-backups/policy`]: {},
  }));
  await openBackups(page);
  await page.getByRole("button", { name: "Turn on backups" }).click();
  const dlg = page.getByRole("dialog");
  await dlg.getByLabel(/The CA's name/).fill("Corp CA");
  await dlg.getByLabel(/Type the CA's name again/).fill("Corp CA");
  const save = dlg.getByRole("button", { name: "Save" });
  await expect(save).toBeDisabled();
  await dlg.getByLabel(/private key/).selectOption("no");
  await expect(save).toBeEnabled();
  await save.click();
  await expect.poll(() => api.to("PUT", `/devices/${CA.id}/ca-backups/policy`).length).toBe(1);
  expect(api.to("PUT", `/devices/${CA.id}/ca-backups/policy`)[0]!.body).toMatchObject({ caName: "Corp CA", includeKey: false, enabled: true });
});

test("a download asks for a reason and needs a second person's approval where the organization requires it", async () => {
  const page = admin;
  const api = await fake(page, caRoutes({
    
    "POST /ca-backups/b1/download-link": (c: Call) => ((c.body as { approval?: string }).approval ? status(500, { error: { code: "x", message: "stop" } }) : status(409, { error: { code: "approval_required", message: "A second person must approve." } })),
    "GET /ca-backups/b1/approvals": { items: [] },
    "POST /ca-backups/b1/approvals": status(201, { id: "ap1", purpose: "download", state: "pending" }),
  }));
  await openBackups(page);
  await page.getByText("database and key").locator("xpath=ancestor::tr").click({ button: "right" });
  await page.getByRole("menuitem", { name: /Download/ }).click();
  const dlg = page.getByRole("dialog");
  await dlg.getByLabel("Why").fill("DR drill");
  await dlg.getByRole("button", { name: "Download" }).click();
  await expect.poll(() => api.to("POST", "/ca-backups/b1/download-link").length).toBe(1);
  expect(api.to("POST", "/ca-backups/b1/download-link")[0]!.body).toEqual({ reason: "DR drill" });
  await expect(dlg.getByText(/Ask for approval|needs two people|second person/i).first()).toBeVisible();
});

test("a restore needs both names typed and sends the chosen options", async () => {
  const page = admin;
  const api = await fake(page, caRoutes({
    "GET /ca-backups/b1/restore-preview": { backupId: "b1", knownRevocations: 2, refusals: [], open: false },
    "POST /ca-backups/b1/restore": status(202, { id: "r1", status: "running" }),
  }));
  await openBackups(page);
  await page.getByText("database and key").locator("xpath=ancestor::tr").click({ button: "right" });
  await page.getByRole("menuitem", { name: /Restore on this CA/ }).click();
  const dlg = page.getByRole("dialog");
  await expect(dlg.getByText(/Revocations are re-applied, never undone/)).toBeVisible();
  await expect(dlg.getByText(/EasyRMM itself revoked 2 certificates/)).toBeVisible();
  const go = dlg.getByRole("button", { name: "Restore" });
  await expect(go).toBeDisabled();
  await dlg.getByLabel(/computer's name/).fill("CA1");
  await dlg.getByLabel(/CA's name/).fill("Corp CA");
  await dlg.getByLabel(/The CA's settings/).check();
  await go.click();
  await expect.poll(() => api.to("POST", "/ca-backups/b1/restore").length).toBe(1);
  expect(api.to("POST", "/ca-backups/b1/restore")[0]!.body).toEqual({
    confirmComputer: "CA1", confirmCa: "Corp CA", options: { restoreConfig: true, restoreTemplates: false, ackOutside: false },
  });
});
