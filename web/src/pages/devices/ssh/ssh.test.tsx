import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";
import { fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Permission } from "../../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../../test/fakeApi";
import { device, history, inventory, metrics } from "../../../test/fixtures";
import { renderApp } from "../../../test/render";
import { REMOVE, requests, changedSettings, currentValues, settingError, sources } from "./sshApi";
import { SETTINGS, type SshStatus, type SshUsers } from "./sshTypes";

const AGENT = {
  version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null,
};
const LINUX = device("d1", "web01", { platform: "linux", osDescription: "Ubuntu 24.04", agent: AGENT, canHarden: true });
const BASE: Permission[] = ["org.view", "site.view", "device.view"];
const VIEWER = sessionView({ isSuperAdmin: false, permissions: BASE });
const ADMIN = sessionView({ isSuperAdmin: false, permissions: [...BASE, "device.harden"] });

const STATUS: SshStatus = {
  version: "OpenSSH_9.6", unit: "ssh", active: true, socketActivated: false, ports: [22], listenAddresses: [],
  settings: [
    { name: "port", value: "22" },
    { name: "permitrootlogin", value: "no", source: "/etc/ssh/sshd_config.d/10-easyrmm-ssh.conf" },
    { name: "passwordauthentication", value: "no", source: "/etc/ssh/sshd_config.d/00-hardening.conf" },
    { name: "maxauthtries", value: "6", source: "/etc/ssh/sshd_config" },
    { name: "ciphers", value: "chacha20-poly1305@openssh.com" },
  ],
  matches: [], hardeningKeys: ["PasswordAuthentication"], cryptoPolicy: "", selinux: "",
  hostKeys: [{ path: "/etc/ssh/ssh_host_ed25519_key", keyType: "ed25519", bits: 256, fingerprint: "SHA256:" + "a".repeat(43), publicKey: "ssh-ed25519 AAAA host" }],
  canRevert: true,
};
const USERS: SshUsers = {
  nextFromUid: null,
  users: [{
    name: "alice", uid: 1000, home: "/home/alice", shell: "/bin/bash", admin: true, locked: false, expired: false, sshAllowed: true,
    keysFile: "/home/alice/.ssh/authorized_keys", keysFileSupported: true,
    keys: [{ id: "0123456789abcdef0123456789abcdef", keyType: "ed25519", bits: 256, fingerprint: "SHA256:" + "b".repeat(43), comment: "alice@laptop" }],
    keyPairs: [{ path: "/home/alice/.ssh/id_ed25519", keyType: "ed25519", bits: 256, fingerprint: "SHA256:" + "c".repeat(43), publicKey: "ssh-ed25519 AAAA alice" }],
  }],
};
const PREVIEW = { diff: "-PermitRootLogin no\n+PermitRootLogin yes", before: [], after: [{ name: "permitrootlogin", value: "yes" }], guards: [], allowed: true };

type Reply = { ok: boolean; data?: unknown; failure?: { code: string; message: string } };
function routes(session: ReturnType<typeof sessionView>, results: Record<string, Reply>, extra: Record<string, unknown> = {}, readiness = { state: "ready", orgCredentialKey: true, canSeal: true, canOpen: true }) {
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(LINUX),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "GET /devices/:id/changes": ok({ changes: [] }),
    "GET /devices/:id/ssh-keys": ok({ keys: [] }),
    "GET /organizations/:id/keystore-readiness": ok(readiness),
    "GET /organizations/:id/ssh-keys": ok({ keys: [] }),
    "POST /devices/:id/winmod-read/:action": (req: { params: Record<string, string> }) =>
      ok({ action: req.params.action, takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: `r-${req.params.action!.replace("linux_ssh.", "")}` }),
    "POST /devices/:id/winmod/:action": (req: { params: Record<string, string> }) =>
      ok({ jobId: "j", runId: `r-${req.params.action!.replace("linux_ssh.", "")}`, action: req.params.action, status: "queued", expiresAt: "2026-11-26T11:00:00Z" }),
    "GET /winmod/runs/:id": (req: { params: Record<string, string> }) => {
      const action = req.params.id!.replace("r-", "");
      return ok({ runId: req.params.id, deviceId: "d1", action, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ...(results[action] ?? { ok: true, data: {} }) });
    },
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}
const base = { status: { ok: true, data: STATUS }, users: { ok: true, data: USERS }, sessions: { ok: true, data: { sessions: [] } } };

describe("settings helpers", () => {
  it("reads the effective values and sources, and sends only what changed", () => {
    const v = currentValues(STATUS.settings);
    expect(v.permitRootLogin).toBe("no");
    expect(v.ports).toBe("22");
    expect(sources(STATUS.settings).permitRootLogin).toContain("10-easyrmm-ssh.conf");
    expect(changedSettings(v, { ...v, permitRootLogin: "yes", maxAuthTries: "4" })).toEqual({ permitRootLogin: "yes", maxAuthTries: 4 });
    expect(changedSettings(v, { ...v, permitRootLogin: REMOVE })).toEqual({ permitRootLogin: "default" });
    expect(changedSettings(v, v)).toEqual({});
  });
  it("checks numbers against their range", () => {
    const d = SETTINGS.find((x) => x.name === "maxAuthTries")!;
    expect(settingError(d, "2")).toBe("From 3 to 10.");
    expect(settingError(d, "x")).toBe("Give a whole number.");
    expect(settingError(d, "5")).toBeNull();
  });
});

describe("the SSH tab", () => {
  it("shows each setting with the file it comes from and offers no change without device.harden", async () => {
    installFakeApi(routes(VIEWER, base, { "GET /devices/:id": ok({ ...LINUX, canHarden: false }) }));
    renderApp("/devices/d1?tab=ssh");
    await screen.findByTestId("ssh-tab");
    await userEvent.click(screen.getByRole("radio", { name: "Settings" }));
    expect(await screen.findByText("10-easyrmm-ssh.conf", { exact: false })).toBeInTheDocument();
    expect(screen.getAllByText("Hardening").length).toBeGreaterThan(1);
    expect(screen.getByRole("button", { name: "Change settings" })).toBeDisabled();
  });

  it("previews a change, then applies it with the typed computer name, the same operation ID and the confirmation", async () => {
    const api = installFakeApi(routes(ADMIN, { ...base, config_preview: { ok: true, data: PREVIEW }, config_apply: { ok: true, data: { change: { opId: "x", state: "armed" }, summary: "Armed." } } }));
    renderApp("/devices/d1?tab=ssh");
    await screen.findByTestId("ssh-tab");
    await userEvent.click(screen.getByRole("radio", { name: "Settings" }));
    await userEvent.click(await screen.findByRole("button", { name: "Change settings" }));
    const dlg = await screen.findByRole("dialog");
    await userEvent.selectOptions(within(dlg).getByLabelText("Root sign-in"), "yes");
    await userEvent.click(within(dlg).getByRole("button", { name: "Preview" }));
    expect(await within(dlg).findByLabelText("Difference")).toHaveTextContent("+PermitRootLogin yes");
    const applyBtn = within(dlg).getByRole("button", { name: /Apply/ });
    expect(applyBtn).toBeDisabled();
    await userEvent.type(within(dlg).getByLabelText(/to confirm/), "web01");
    await userEvent.click(applyBtn);
    await waitFor(() => expect(api.callsTo("POST /devices/:id/winmod/:action").length).toBe(2));
    const [prev, apply] = api.callsTo("POST /devices/:id/winmod/:action").map((c) => c.body as { params: Record<string, unknown>; confirm?: string });
    expect(prev!.params).toMatchObject({ permitRootLogin: "yes" });
    expect(prev!.confirm).toBeUndefined();
    expect(apply!.params).toMatchObject({ permitRootLogin: "yes", computer: "web01", opId: prev!.params.opId });
    expect(apply!.confirm).toBe("linux_ssh.config_apply:web01");
  });

  it("does not offer apply when a guard refuses, and says why", async () => {
    const refused = { ...PREVIEW, allowed: false, guards: [{ code: "no_way_in", ok: false, message: "alice could not sign in." }] };
    installFakeApi(routes(ADMIN, { ...base, config_preview: { ok: true, data: refused } }));
    renderApp("/devices/d1?tab=ssh");
    await screen.findByTestId("ssh-tab");
    await userEvent.click(screen.getByRole("radio", { name: "Settings" }));
    await userEvent.click(await screen.findByRole("button", { name: "Change settings" }));
    const dlg = await screen.findByRole("dialog");
    await userEvent.selectOptions(within(dlg).getByLabelText("Root sign-in"), "yes");
    await userEvent.click(within(dlg).getByRole("button", { name: "Preview" }));
    expect(await within(dlg).findByText("No administrator could sign in after this")).toBeInTheDocument();
    expect(within(dlg).getByRole("button", { name: /Apply/ })).toBeDisabled();
  });

  it("shows the banner of an open change", async () => {
    const change = { id: "c1", deviceId: "d1", module: "linux_ssh", kind: "manual", status: "armed", open: true, windowSeconds: 600, armedAt: null, deadline: new Date(Date.now() + 300_000).toISOString(), keepJobId: null, alreadyReverted: false, createdAt: "", keptAt: null, closedAt: null, hostState: null };
    installFakeApi(routes(ADMIN, base, { "GET /devices/:id/changes": ok({ changes: [change] }) }));
    renderApp("/devices/d1?tab=ssh");
    expect(await screen.findByTestId("revert-banner")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Keep the change" })).toBeInTheDocument();
  });

  it("lists authorized keys, opens the row menu on right-click and removes a key with the typed account", async () => {
    const api = installFakeApi(routes(ADMIN, { ...base, authkey_remove: { ok: true, data: { user: "alice", path: "", id: "x", added: false, summary: "Removed." } } }));
    renderApp("/devices/d1?tab=ssh&ssh=keys");
    const row = (await screen.findByText("alice")).closest("tr")!;
    await userEvent.click(within(row).getByRole("button", { name: "alice" }));
    const keyRow = (await screen.findByText("alice@laptop")).closest("tr")!;
    fireEvent.contextMenu(keyRow);
    await userEvent.click(await screen.findByRole("menuitem", { name: "Remove this key…" }));
    const dlg = await screen.findByRole("dialog");
    await userEvent.type(within(dlg).getByLabelText(/to confirm/), "alice");
    await userEvent.click(within(dlg).getByRole("button", { name: "Remove the key" }));
    await waitFor(() => expect(api.callsTo("POST /devices/:id/winmod/:action").length).toBe(1));
    const call = api.callsTo("POST /devices/:id/winmod/:action")[0]!.body as { params: unknown; confirm: string };
    expect(call.params).toEqual({ user: "alice", keyId: "0123456789abcdef0123456789abcdef" });
    expect(call.confirm).toBe("linux_ssh.authkey_remove:alice");
  });

  it("adds a key as a line the person pasted, after the account is typed", async () => {
    const api = installFakeApi(routes(ADMIN, { ...base, authkey_add: { ok: true, data: { changed: true, id: "x", fingerprint: "SHA256:x" } } }));
    renderApp("/devices/d1?tab=ssh&ssh=keys");
    const row = (await screen.findByText("alice")).closest("tr")!;
    fireEvent.contextMenu(row);
    await userEvent.click(await screen.findByRole("menuitem", { name: "Add a key…" }));
    const dlg = await screen.findByRole("dialog");
    await userEvent.type(within(dlg).getByLabelText("Public key"), "ssh-ed25519 AAAAC3 me@x");
    const add = within(dlg).getByRole("button", { name: "Add the key" });
    expect(add).toBeDisabled();
    await userEvent.type(within(dlg).getByLabelText(/to confirm/), "alice");
    await userEvent.click(add);
    await waitFor(() => expect(api.callsTo("POST /devices/:id/winmod/:action").length).toBe(1));
    const call = api.callsTo("POST /devices/:id/winmod/:action")[0]!.body as { params: unknown; confirm: string };
    expect(call.params).toEqual({ user: "alice", key: "ssh-ed25519 AAAAC3 me@x" });
    expect(call.confirm).toBe("linux_ssh.authkey_add:alice");
  });

  it("with the keystore sealed, backups stay possible and restoring or showing is disabled, with the notice", async () => {
    installFakeApi(routes(ADMIN, base, {}, { state: "sealed", orgCredentialKey: true, canSeal: true, canOpen: false }));
    renderApp("/devices/d1?tab=ssh&ssh=host");
    expect(await screen.findByText(/New secrets can still be saved/)).toBeInTheDocument();
    expect(await screen.findByRole("button", { name: "Back up all" })).toBeEnabled();
    expect(screen.getByRole("button", { name: "Put a backed-up key back" })).toBeDisabled();
  });

  it("with the keystore not set up, backing up and making a new host key are disabled", async () => {
    installFakeApi(routes(ADMIN, base, {}, { state: "not_set_up", orgCredentialKey: false, canSeal: false, canOpen: false }));
    renderApp("/devices/d1?tab=ssh&ssh=host");
    expect(await screen.findByText(/keystore is not set up/)).toBeInTheDocument();
    expect(await screen.findByRole("button", { name: "Back up all" })).toBeDisabled();
  });

  it("shows a read failure in words", async () => {
    installFakeApi(routes(ADMIN, { ...base, status: { ok: false, failure: { code: "x", message: "sshd is not installed." } } }));
    renderApp("/devices/d1?tab=ssh");
    expect(await screen.findByText("sshd is not installed.")).toBeInTheDocument();
  });

  it("is not a tab of a Windows computer", async () => {
    installFakeApi({ ...routes(ADMIN, base), "GET /devices/:id": ok(device("d1", "WIN1", { platform: "windows", agent: AGENT })) } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices/d1?tab=ssh");
    await waitFor(() => expect(screen.queryByTestId("ssh-tab")).not.toBeInTheDocument());
  });
});

// A failing preview keeps the person on the form with the computer's message.
describe("a refused run", () => {
  it("shows the computer's message", async () => {
    installFakeApi(routes(ADMIN, { ...base, config_preview: { ok: false, failure: { code: "revert_pending", message: "busy" } } }));
    renderApp("/devices/d1?tab=ssh&ssh=settings");
    await userEvent.click(await screen.findByRole("button", { name: "Change settings" }));
    const dlg = await screen.findByRole("dialog");
    await userEvent.selectOptions(within(dlg).getByLabelText("Root sign-in"), "yes");
    await userEvent.click(within(dlg).getByRole("button", { name: "Preview" }));
    expect(await within(dlg).findByText(/Another change on this computer is waiting/)).toBeInTheDocument();
  });
});

// The requests the console sends are the ones the server's catalogue takes: testdata/sshcontract/console_requests.json is
// what each builder gives, and the server's test (winmod/linuxssh/contract_test.go) checks the same file against the catalogue.
describe("the console's requests (contract)", () => {
  // The tests run from the web folder.
  const file = resolve(process.cwd(), "..", "testdata", "sshcontract", "console_requests.json");
  const fixture = JSON.parse(readFileSync(file, "utf8")) as { builder?: string; args?: unknown[]; action: string; params: Record<string, unknown>; confirm?: string }[];
  const built = fixture.filter((r) => r.builder);

  it("covers every builder", () => {
    expect(new Set(built.map((r) => r.builder))).toEqual(new Set(Object.keys(requests)));
  });

  it.each(built.map((r) => [`${r.builder} ${JSON.stringify(r.args)}`, r] as const))("%s", (_, r) => {
    const build = requests[r.builder as keyof typeof requests] as (...a: unknown[]) => { action: string; params?: Record<string, unknown>; confirm?: string };
    const args = (r.args ?? []).map((a) => (a === null ? undefined : a));
    const got = build(...args);
    expect(got.action).toBe(r.action);
    expect(got.params ?? {}).toEqual(r.params);
    expect(got.confirm).toBe(r.confirm);
  });
});
