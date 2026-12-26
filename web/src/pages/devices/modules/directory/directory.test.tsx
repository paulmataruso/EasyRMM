import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceRole, DeviceRoles } from "../../../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeReply } from "../../../../test/fakeApi";
import { device, history, inventory, metrics } from "../../../../test/fixtures";
import { renderApp } from "../../../../test/render";
import { DEVICE_MODULE_TABS, moduleTabState } from "../moduleTabs";
import { ROLE_VIEWS } from "../roles/registry";
import type { DirectoryHealth, DirectoryStatus, GroupPage, MemberPage, UserPage } from "./types";

// The Directory tab (ADR-0075, A8): detection, reads, the help-desk actions and the one-time password.

const AGENT = {
  version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null,
};
const DC = device("d1", "DC1", { platform: "windows", osDescription: "Windows Server 2025", agent: AGENT });
const ROLE: DeviceRole = { name: "ad_ds", state: "present", module: "active_directory", label: "Active Directory", enabled: true };
const roles = (r: DeviceRole[]): DeviceRoles => ({ known: true, reportedAt: "2026-11-26T10:00:00Z", roles: r });

const TECH = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "ad.view", "ad.helpdesk"] });
const ORGADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "ad.view", "ad.helpdesk", "ad.manage", "ad.view_sensitive"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "ad.view"] });

const STATUS: DirectoryStatus = {
  domain: "corp.test", domainSid: "S-1-5-21-1-2-3", forest: "corp.test", forestRootSid: "S-1-5-21-1-2-3", domainMode: "Windows2016Domain",
  forestMode: "Windows2016Forest", controller: "dc1.corp.test", readOnly: false, globalCatalog: true, pdcEmulator: "dc1.corp.test",
  recycleBinEnabled: false,
  passwordPolicy: { minLength: 7, complexity: true, historyCount: 24, maxAgeDays: 42, lockoutThreshold: 5, lockoutDurationMinutes: 30, lockoutObservationMinutes: 30 },
};
const HEALTH: DirectoryHealth = {
  controller: "dc1.corp.test", domain: "corp.test",
  checks: [
    { name: "replication", state: "critical", detail: "The directory reports replication failures." },
    { name: "services", state: "ok", detail: "The directory services are running." },
  ],
  replication: { failureCount: 2, oldestFailureAt: "2026-11-26T05:00:00Z", partners: [] },
};
const row = (over: Partial<UserPage["items"][number]>): UserPage["items"][number] => ({
  id: "S-1-5-21-1-2-3-1104", sam: "ann", name: "Ann Ordinary", upn: "ann@corp.test", enabled: true, lockedOut: false, passwordExpired: false,
  protection: "none", reason: "", ...over,
});
const USERS: UserPage = {
  items: [
    row({}),
    row({ id: "S-1-5-21-1-2-3-1105", sam: "bob", name: "Bob Locked", lockedOut: true }),
    row({ id: "S-1-5-21-1-2-3-1107", sam: "admin2", name: "Admin Two", protection: "protected", reason: "it is, or is inside, a privileged group" }),
  ],
  next: null, scanned: 3, domainSid: "S-1-5-21-1-2-3",
};
const GROUPS: GroupPage = {
  items: [{ id: "S-1-5-21-1-2-3-1300", sam: "Sales", name: "Sales", scope: "global", category: "security", description: "Sales staff", protection: "none", reason: "" }],
  next: null, scanned: 1, domainSid: "S-1-5-21-1-2-3",
};
const MEMBERS: MemberPage = { items: [{ id: "S-1-5-21-1-2-3-1104", sam: "ann", name: "Ann Ordinary", kind: "user", key: "ann" }], next: null, total: 1 };
let DOMAINS: unknown = { enabled: true, domains: [] };
const GENERATED = "Gx7#kQ9-mP2$rT5&vW8z";

/** A controller: each action answers with its own data; a refusal can be set per action. */
function controller(refuse: Record<string, { code: string; message: string }> = {}, session = TECH) {
  const data: Record<string, unknown> = {
    status: STATUS, health_read: HEALTH, user_list: USERS, group_list: GROUPS, group_members: MEMBERS,
    user_reset_password: { mustChange: true, unlocked: false }, ou_tree: { parent: "DC=corp,DC=test", items: [{ dn: "OU=Staff,DC=corp,DC=test", name: "Staff", kind: "ou", protectedFromDelete: true, writable: true }] },
    user_create: { id: "S-1-5-21-1-2-3-2001", sam: "bob2", name: "Bob Two" }, group_create: { id: "g", sam: "G", name: "G" }, computer_list: { items: [{ id: "S-1-5-21-1-2-3-3001", sam: "PC1$", name: "PC1", dnsName: "pc1.corp.test", os: "Windows 11", enabled: true, controller: false }, { id: "S-1-5-21-1-2-3-3002", sam: "DC1$", name: "DC1", dnsName: "dc1.corp.test", os: "Server", enabled: true, controller: true }], next: null, scanned: 2 },
    user_get: { id: "S-1-5-21-1-2-3-1104", sam: "ann", upn: "ann@corp.test", name: "Ann Ordinary", displayName: "Ann", givenName: "", surname: "", description: "", mail: "", telephone: "", title: "", department: "", company: "", office: "", ou: "DC=corp,DC=test", accountExpiresAt: "2030-01-01T00:00:00Z", groups: [], protection: "none", reason: "" },
    user_set: { changed: ["upn"] },
    computer_disable: { done: true }, group_remove_member: { done: true },
    privileged_members: { groups: [{ id: "S-1-5-21-1-2-3-512", name: "Domain Admins", tier: 1, total: 1, changedAt: null, members: [{ id: "S-1-5-21-1-2-3-500", name: "Administrator", kind: "user" }] }] }, user_disable: { done: true }, user_unlock: { done: true },
  };
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(DC),
    "GET /devices/:id/roles": ok(roles([ROLE])),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /organizations/:id/ad/domains": ok(DOMAINS),
    "GET /devices/:id/disks": ok({ items: [] }),
    "POST /devices/:id/winmod-read/:action": (req): FakeReply => {
      const action = req.params.action!.replace("active_directory.", "");
      return ok({ action, takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: `r-${action}` });
    },
    "POST /devices/:id/winmod/:action": (req): FakeReply => {
      const action = req.params.action!.replace("active_directory.", "");
      const generated = action === "user_reset_password" && !(req.body as { params: { password?: string } }).params.password;
      return ok({ jobId: "j", runId: `r-${action}`, action, status: "queued", expiresAt: "2026-11-26T11:00:00Z", ...(generated ? { generated: { password: GENERATED } } : {}) });
    },
    "GET /winmod/runs/:id": (req): FakeReply => {
      const action = req.params.id!.replace("r-", "");
      const base = { runId: req.params.id, deviceId: "d1", action, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z" };
      return refuse[action] ? ok({ ...base, ok: false, failure: refuse[action] }) : ok({ ...base, ok: true, data: data[action] });
    },
  } as Parameters<typeof installFakeApi>[0];
}

/** The view with one of its sections chosen. */
const at = (section: string) => `/devices/d1?tab=roles&section=${section}`;
const listed = () => screen.findByText("Ann Ordinary");

describe("the Directory tab", () => {
  it("is a view of the Roles tab, offered only where a domain controller was found and the viewer may read it", () => {
    const tab = DEVICE_MODULE_TABS.find((t) => t.id === "roles")!;
    expect(ROLE_VIEWS.some((v) => v.module === "active_directory" && v.permission === "ad.view")).toBe(true);
    expect(tab.views?.some((v) => v.module === "active_directory")).toBe(true);
    const can = (p: string) => p === "ad.view";
    expect(moduleTabState(tab, roles([ROLE]), can)).toBe("shown");
    expect(moduleTabState(tab, roles([]), can)).toBe("absent");
  });

  it("reads the domain and its health by itself, then lists users with their protection", async () => {
    const api = installFakeApi(controller());
    renderApp("/devices/d1?tab=roles");
    expect(screen.queryByRole("button", { name: /read now|list users|list groups|list computers/i })).toBeNull();
    await screen.findByText("Critical");
    expect(screen.getAllByText("dc1.corp.test").length).toBeGreaterThan(0);
    expect(screen.getByText(/Off: a deleted object is gone for good/)).toBeInTheDocument();
    expect(screen.getByText("Critical")).toBeInTheDocument();
    expect(screen.getByText(/Changes are made through this controller/)).toBeInTheDocument();
    // Each section is chosen from the list on the left; the one not chosen is not on the page.
    expect(screen.queryByText("Ann Ordinary")).toBeNull();
    await userEvent.click(screen.getByRole("tab", { name: "Users" }));
    await listed();
    expect(screen.queryByText("Directory health")).toBeNull();
    expect(screen.queryByRole("tab", { name: "Privileged accounts" })).toBeNull();
    // A protected account is marked and has no buttons; a locked one can be unlocked.
    const admin = screen.getByText("Admin Two").closest("tr")!;
    expect(within(admin).getByText("Protected")).toBeInTheDocument();
    expect(within(admin).queryByRole("button")).toBeNull();
    const bob = screen.getByText("Bob Locked").closest("tr")!;
    expect(within(bob).getByRole("button", { name: "Unlock" })).toBeInTheDocument();
  });

  it("says which account changes will be made as, and that they are refused while the keystore is sealed", async () => {
    const api = installFakeApi(controller());
    api.on("GET /devices/:id/ad-account", ok({ applies: true, username: "CORP\\svc", level: "organization", ready: false }));
    renderApp("/devices/d1?tab=roles");
    await screen.findByText("Critical");
    expect(await screen.findByText("CORP\\svc (the organization's)")).toBeInTheDocument();
    expect(screen.getByText(/The keystore is sealed/)).toBeInTheDocument();
  });

  it("offers no action to someone without the help-desk permission", async () => {
    installFakeApi(controller({}, VIEWER));
    renderApp(at("users"));
    await listed();
    expect(screen.queryByRole("button", { name: "Unlock" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Disable" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Reset password" })).toBeNull();
  });

  it("asks for the account's name before disabling, and sends the typed confirmation", async () => {
    const api = installFakeApi(controller());
    renderApp(at("users"));
    await listed();
    const ann = screen.getByText("Ann Ordinary").closest("tr")!;
    await userEvent.click(within(ann).getByRole("button", { name: "Disable" }));
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Disable" });
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Type ann to confirm/), "ann");
    await userEvent.click(go);
    await screen.findByText(/Done\./);
    const sent = api.callsTo("POST /devices/:id/winmod/:action").find((c) => c.params.action === "active_directory.user_disable")!;
    expect(sent.body).toEqual({ params: { id: "S-1-5-21-1-2-3-1104" }, confirm: "active_directory.user_disable:S-1-5-21-1-2-3-1104" });
  });

  it("shows a generated password once, and sends none", async () => {
    const api = installFakeApi(controller());
    renderApp(at("users"));
    await listed();
    const ann = screen.getByText("Ann Ordinary").closest("tr")!;
    await userEvent.click(within(ann).getByRole("button", { name: "Reset password" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText(/Type ann to confirm/), "ann");
    await userEvent.click(within(dialog).getByRole("button", { name: "Reset password" }));
    await within(dialog).findByText(GENERATED);
    const sent = api.callsTo("POST /devices/:id/winmod/:action").find((c) => c.params.action === "active_directory.user_reset_password")!;
    expect(JSON.stringify(sent.body)).not.toContain(GENERATED);
    expect((sent.body as { params: Record<string, unknown> }).params).toMatchObject({ id: "S-1-5-21-1-2-3-1104", mustChange: true, unlock: false });
    expect((sent.body as { params: Record<string, unknown> }).params).not.toHaveProperty("password");
    expect(within(dialog).getByText(/Other controllers may take a few moments/)).toBeInTheDocument();
    // Closed, it is gone: opening the dialog again shows no password.
    await userEvent.click(within(dialog).getAllByRole("button", { name: "Close" }).at(-1)!);
    expect(screen.queryByText(GENERATED)).toBeNull();
    await userEvent.click(within(screen.getByText("Ann Ordinary").closest("tr")!).getByRole("button", { name: "Reset password" }));
    expect(screen.queryByText(GENERATED)).toBeNull();
  });

  it("says what a refusal by the controller was, in its own words", async () => {
    installFakeApi(controller({ user_reset_password: { code: "partial", message: "The password was changed, but the must-change flag or the unlock was not." } }));
    renderApp(at("users"));
    await listed();
    await userEvent.click(within(screen.getByText("Ann Ordinary").closest("tr")!).getByRole("button", { name: "Reset password" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText(/Type ann to confirm/), "ann");
    await userEvent.click(within(dialog).getByRole("button", { name: "Reset password" }));
    await within(dialog).findByText(/The password was changed, but the must-change flag/);
    expect(screen.queryByText(GENERATED)).toBeNull();
  });

  it("explains a controller without the PowerShell module", async () => {
    installFakeApi(controller({ status: { code: "module_missing", message: "x" } }));
    renderApp("/devices/d1?tab=roles");
    await screen.findByText(/RSAT-AD-PowerShell/);
  });

  it("lists a group's members", async () => {
    installFakeApi(controller());
    renderApp(at("groups"));
    await userEvent.click(await screen.findByRole("button", { name: "Members" }));
    await screen.findByText(/1 direct member/);
    expect(screen.getAllByText("Ann Ordinary").length).toBeGreaterThan(0);
  });

  it("creates a user: a container, a typed confirmation, the generated password shown once", async () => {
    const api = installFakeApi(controller({}, ORGADMIN));
    renderApp(at("users"));
    await listed();
    await userEvent.click(screen.getByRole("button", { name: "Create user" }));
    const dialog = await screen.findByRole("dialog", { name: "Create a user" });
    await userEvent.type(within(dialog).getByLabelText(/Sign-in name/), "bob2");
    await userEvent.type(within(dialog).getByLabelText("Full name"), "Bob Two");
    await userEvent.type(within(dialog).getByLabelText("Account expires on (optional)"), "2031-02-03");
    await userEvent.type(within(dialog).getByLabelText(/Type bob2 to confirm/), "bob2");
    await userEvent.click(within(dialog).getByRole("button", { name: "Create user" }));
    await within(dialog).findByText(/The user was created/);
    const sent = api.callsTo("POST /devices/:id/winmod/:action").find((c) => c.params.action === "active_directory.user_create")!;
    expect(sent.body).toMatchObject({ params: { ou: "DC=corp,DC=test", sam: "bob2", name: "Bob Two", mustChange: true, accountExpires: "2031-02-03" }, confirm: "active_directory.user_create:bob2" });
    expect((sent.body as { params: Record<string, unknown> }).params).not.toHaveProperty("password");
  });

  it("edits the sign-in name and sets or removes the account expiry", async () => {
    const api = installFakeApi(controller({}, ORGADMIN));
    renderApp(at("users"));
    await listed();
    await userEvent.click(within(screen.getByText("Ann Ordinary").closest("tr")!).getByRole("button", { name: "Edit" }));
    const dialog = await screen.findByRole("dialog");
    const upn = await within(dialog).findByLabelText("Sign-in name (UPN)");
    await userEvent.clear(upn);
    await userEvent.type(upn, "ann@new.test");
    await userEvent.type(within(dialog).getByLabelText("Account expires on"), "2032-05-06");
    await userEvent.click(within(dialog).getByRole("button", { name: "Save" }));
    await within(dialog).findByText(/Saved/);
    const sets = () => api.callsTo("POST /devices/:id/winmod/:action").filter((c) => c.params.action === "active_directory.user_set");
    expect(sets()[0]!.body).toEqual({ params: { id: "S-1-5-21-1-2-3-1104", upn: "ann@new.test", accountExpires: "2032-05-06" }, confirm: "active_directory.user_set:S-1-5-21-1-2-3-1104" });
    await userEvent.click(within(dialog).getAllByRole("button", { name: "Close" }).at(-1)!);
    await userEvent.click(within(screen.getByText("Ann Ordinary").closest("tr")!).getByRole("button", { name: "Edit" }));
    const again = await screen.findByRole("dialog");
    await userEvent.click(await within(again).findByRole("checkbox", { name: /Remove the expiry/ }));
    await userEvent.click(within(again).getByRole("button", { name: "Save" }));
    await within(again).findByText(/Saved/);
    expect(sets()[1]!.body).toEqual({ params: { id: "S-1-5-21-1-2-3-1104", noExpiry: true }, confirm: "active_directory.user_set:S-1-5-21-1-2-3-1104" });
  });

  it("lists computers without offering a change to a domain controller, and shows the privileged groups to those who may", async () => {
    installFakeApi(controller({}, ORGADMIN));
    renderApp(at("computers"));
    const dc = (await screen.findByText("dc1.corp.test", { selector: "td" })).closest("tr")!;
    expect(within(dc).getByText("Domain controller")).toBeInTheDocument();
    expect(within(dc).queryByRole("button", { name: "Disable" })).toBeNull();
    expect(within(screen.getByText("pc1.corp.test").closest("tr")!).getByRole("button", { name: "Disable" })).toBeInTheDocument();
    await userEvent.selectOptions(screen.getByRole("combobox", { name: "Directory section" }), "privileged");
    await screen.findByText("Administrator");
  });

  it("reads only, and points to the chosen controller, when changes go through another one", async () => {
    DOMAINS = {
      enabled: true,
      domains: [{ sid: "S", name: "corp.test", pinned: null, chosen: "d2", why: "pdc", lockedOut: 0, replicationFailures: 0, worst: "ok",
        controllers: [{ deviceId: "d1", name: "DC1", online: true, stale: false, readOnly: false, pdc: false, health: "healthy", controller: "dc1", siteId: "s" },
                      { deviceId: "d2", name: "DC2", online: true, stale: false, readOnly: false, pdc: true, health: "healthy", controller: "dc2", siteId: "s" }] }],
    };
    try {
      installFakeApi(controller({}, ORGADMIN));
      renderApp(at("users"));
      await listed();
      await screen.findByText("Changes go to another controller");
      expect(screen.getByRole("link", { name: "Go to DC2" })).toHaveAttribute("href", "/devices/d2?tab=roles");
      expect(screen.queryByRole("button", { name: "Create user" })).toBeNull();
      expect(screen.queryByRole("button", { name: "Reset password" })).toBeNull();
    } finally {
      DOMAINS = { enabled: true, domains: [] };
    }
  });
});
