import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { LogSettings, MaintenanceWindow, Permission, SoftwarePolicy } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// Settings on the page of the level they change (ADR-0143, slice L2): the Software and Maintenance windows tabs, an
// organization's log settings on its Logs tab, and the session wallpaper named on its Remote access tab.

const location = () => screen.getByTestId("location").textContent;

const SITE = { id: "s1", organizationId: "o1", organizationName: "Acme", name: "Main office", timezone: "UTC", notes: "", deviceGroupCount: 1, createdAt: "2026-11-01T10:00:00Z", updatedAt: "2026-11-01T10:00:00Z", canManage: true, openNow: null };
const GROUP = { id: "g1", siteId: "s1", organizationId: "o1", organizationName: "Acme", siteName: "Main office", name: "Front desk", description: "", deviceCount: 0, createdAt: "2026-11-01T10:00:00Z", updatedAt: "2026-11-01T10:00:00Z", verboseUntil: null, canManage: true, canEditDevices: true };

function policy(id: string, name: string, extra: Partial<SoftwarePolicy>): SoftwarePolicy {
  return {
    id, organizationId: "o1", catalogEntryId: "e1", entryName: name, identifier: name, source: "apt", entryEnabled: true, scope: "org",
    siteId: null, siteName: "", groupId: null, groupName: "", action: "install", enabled: true, autoInstall: false, lastAppliedAt: null, lastAppliedDevices: null, ...extra,
  };
}

const POLICIES = [
  policy("p1", "everywhere", {}),
  policy("p2", "main-office", { scope: "site", siteId: "s1", siteName: "Main office" }),
  policy("p3", "front-desk", { scope: "group", siteId: "s1", siteName: "Main office", groupId: "g1", groupName: "Front desk" }),
  policy("p4", "branch", { scope: "site", siteId: "s2", siteName: "Branch" }),
];

const WINDOW: MaintenanceWindow = {
  id: "w1", organizationId: "o1", siteId: "s1", siteName: "Main office", name: "Nightly patching", kind: "weekly", days: [6], start: "22:00",
  lengthMinutes: 240, enabled: true, purpose: "notifications", active: false, createdAt: "2026-11-01T10:00:00Z", canEdit: true,
};

const LOGS: LogSettings = {
  set: { retentionDays: null, mode: null, deviceDailyBytes: null, organizationDailyBytes: null, maxSizeBytes: null, sharePercent: null },
  effective: { retentionDays: 30, mode: "store", deviceDailyBytes: 256 << 20, organizationDailyBytes: 0, maxSizeBytes: 0, sharePercent: 0 },
  storeReady: true,
};

const BASE: Permission[] = ["org.view", "site.view", "device.view"];
const viewer = (...more: Permission[]) => sessionView({ isSuperAdmin: false, permissions: [...BASE, ...more] });

function install(session = viewer(), extra: Record<string, unknown> = {}) {
  return installFakeApi({
    ...baseRoutes(session),
    "GET /organizations": ok({ items: [org("o1", "Acme")] }),
    "GET /organizations/:id": ok(org("o1", "Acme")),
    "GET /organizations/:id/sites": ok({ items: [SITE] }),
    "GET /sites": ok({ items: [SITE] }),
    "GET /sites/:id": ok(SITE),
    "GET /sites/:id/device-groups": ok({ items: [GROUP] }),
    "GET /device-groups/:id": ok(GROUP),
    "GET /devices": ok({ items: [] }),
    "GET /settings/certificates": ok({ certificates: [] }),
    "GET /patching": ok({ configured: false }),
    "GET /software/policies": ok({ items: POLICIES }),
    "GET /software/catalog": ok({ items: [] }),
    "GET /software/autoinstall": ok({ items: [] }),
    "GET /maintenance-windows": ok({ windows: [WINDOW] }),
    "GET /organizations/:id/log-settings": ok(LOGS),
    "PUT /organizations/:id/log-settings": ok(LOGS),
    "GET /organizations/:id/syslog-destinations": ok({ items: [] }),
    "GET /wallpaper/organizations/:id": ok({ design: "Acme blue", show: true }),
    "GET /organizations/:id/rdp-credentials-settings": ok({ sharedEnabled: false }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0]);
}

/** A platform administrator of the MSP: holds settings.manage everywhere. */
const msp = (...more: Permission[]) => {
  const held: Permission[] = [...BASE, "org.manage", "settings.manage", ...more];
  return sessionView({ isSuperAdmin: false, permissions: held, globalPermissions: held });
};

const rowOf = (name: string) => screen.getByText(name, { selector: "div" }).closest("tr")!;

describe("the Software tab", () => {
  it.each([
    ["/organizations/o1", ["everywhere", "main-office", "front-desk", "branch"]],
    ["/sites/s1", ["everywhere", "main-office", "front-desk"]],
    ["/groups/g1", ["everywhere", "main-office", "front-desk"]],
  ])("shows at %s the policies that concern it", async (path, names) => {
    install(viewer("software.manage"));
    renderApp(`${path}?tab=software`);
    await screen.findByRole("heading", { name: "Installs on check-in" });
    expect(screen.getByRole("tab", { name: "Software" })).toHaveAttribute("aria-selected", "true");
    await screen.findByText("everywhere", { selector: "div" });
    expect(screen.getAllByRole("row").slice(1).map((r) => r.querySelector("div")?.textContent)).toEqual(names);
    // The scope is the page's: nothing to choose.
    expect(screen.queryByLabelText("Organization")).not.toBeInTheDocument();
  });

  it("asks for what installs on check-in in the page's own scope", async () => {
    const server = install(viewer("software.manage"));
    renderApp("/groups/g1?tab=software");
    await screen.findByText("Nothing installs on check-in here");
    const q = server.call("GET /software/autoinstall").query;
    expect([q.get("organizationId"), q.get("siteId"), q.get("groupId")]).toEqual(["o1", "s1", "g1"]);
  });

  it("marks what is set above as inherited, with the page to change it on", async () => {
    install(viewer("software.manage"));
    renderApp("/groups/g1?tab=software");
    await screen.findByText("everywhere", { selector: "div" });
    expect(within(rowOf("everywhere")).getByRole("link", { name: /^Change/ })).toHaveAttribute("href", "/organizations/o1?tab=software");
    expect(within(rowOf("main-office")).getByRole("link", { name: /^Change/ })).toHaveAttribute("href", "/sites/s1?tab=software");
    expect(within(rowOf("main-office")).queryByRole("button")).not.toBeInTheDocument();
    expect(within(rowOf("front-desk")).getByRole("button", { name: /^Edit/ })).toBeInTheDocument();
  });

  it("makes a new policy for the page's level", async () => {
    const entry = { id: "e1", organizationId: "o1", name: "7-Zip", identifier: "7zip", source: "choco", versionConstraint: "", installCommand: "", uninstallCommand: "", notes: "", enabled: true, createdAt: "", updatedAt: "" };
    const server = install(viewer("software.manage"), { "GET /software/catalog": ok({ items: [entry] }), "POST /software/policies": { status: 201, body: {} } });
    const user = userEvent.setup();
    renderApp("/sites/s1?tab=software");
    await user.click(await screen.findByRole("button", { name: "New policy" }));
    const dialog = await screen.findByRole("dialog", { name: "New policy" });
    expect(within(dialog).getByText("Applies to this site.")).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("POST /software/policies")).toHaveLength(1));
    expect(server.call("POST /software/policies").body).toMatchObject({ catalogEntryId: "e1", scope: "site", siteId: "s1", groupId: null });
  });

  it("is hidden without software.manage", async () => {
    const server = install();
    renderApp("/organizations/o1?tab=software");
    expect(await screen.findByRole("heading", { name: "Acme", level: 1 })).toBeInTheDocument();
    expect(screen.queryByRole("tab", { name: "Software" })).not.toBeInTheDocument();
    expect(server.callsTo("GET /software/policies")).toHaveLength(0);
  });

  it.each([
    ["", "/organizations"],
    ["&organizationId=o1", "/organizations/o1?tab=software"],
    ["&organizationId=o1&siteId=s1", "/sites/s1?tab=software"],
    ["&groupId=g1", "/groups/g1?tab=software"],
  ])("is where the old /software?tab=policies%s goes", async (query, to) => {
    install(viewer("software.manage"));
    renderApp(`/software?tab=policies${query}`);
    await waitFor(() => expect(location()).toBe(to));
  });
});

describe("the Maintenance windows tab", () => {
  it("shows every site's windows at the organization, the site named, and offers to add one", async () => {
    const server = install(viewer("monitoring.view", "monitoring.manage"));
    renderApp("/organizations/o1?tab=maintenance-windows");
    const row = (await screen.findByText("Nightly patching")).closest("tr")!;
    expect(within(row).getByText("Main office")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Add window" })).toBeInTheDocument();
    expect(server.call("GET /maintenance-windows").query.get("organizationId")).toBe("o1");
    expect(server.call("GET /maintenance-windows").query.get("siteId")).toBeNull();
  });

  it("shows a site's own at the site and adds to it without asking which", async () => {
    const server = install(viewer("monitoring.view", "monitoring.manage"), { "POST /sites/s1/maintenance-windows": { status: 201, body: WINDOW } });
    const user = userEvent.setup();
    renderApp("/sites/s1?tab=maintenance-windows");
    await screen.findByText("Nightly patching");
    expect(server.call("GET /maintenance-windows").query.get("siteId")).toBe("s1");
    expect(screen.queryByRole("columnheader", { name: "Site" })).not.toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Add window" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).queryByLabelText("Site")).not.toBeInTheDocument();
    await user.type(within(dialog).getByLabelText(/^Name/), "Weekend");
    await user.click(within(dialog).getByRole("button", { name: "Add window" }));
    await waitFor(() => expect(server.callsTo("POST /sites/s1/maintenance-windows")).toHaveLength(1));
  });

  it("offers no adding to someone who only views", async () => {
    install(viewer("monitoring.view"), { "GET /maintenance-windows": ok({ windows: [] }) });
    renderApp("/organizations/o1?tab=maintenance-windows");
    expect(await screen.findByText("No maintenance windows")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Add window" })).not.toBeInTheDocument();
  });

  it("is hidden without monitoring.view", async () => {
    const server = install();
    renderApp("/sites/s1?tab=maintenance-windows");
    expect(await screen.findByRole("heading", { name: "Main office", level: 1 })).toBeInTheDocument();
    expect(screen.queryByRole("tab", { name: "Maintenance windows" })).not.toBeInTheDocument();
    expect(server.callsTo("GET /maintenance-windows")).toHaveLength(0);
  });
});

describe("an organization's Logs tab", () => {
  it("edits the organization's own retention for who holds settings.manage", async () => {
    const server = install(msp());
    const user = userEvent.setup();
    renderApp("/organizations/o1?tab=logs");
    await user.selectOptions(await screen.findByLabelText(/^Keep logs for/), "90");
    expect(screen.queryByLabelText(/^Size cap/)).not.toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PUT /organizations/:id/log-settings")).toHaveLength(1));
    expect(server.call("PUT /organizations/:id/log-settings").body).toMatchObject({ retentionDays: 90, mode: null, maxSizeBytes: null });
    expect(screen.getByRole("link", { name: "Settings, Log settings" })).toHaveAttribute("href", "/settings?tab=log-settings");
  });

  it("is read only for the organization's own administrator", async () => {
    install(viewer("org.manage"));
    renderApp("/organizations/o1?tab=logs");
    expect(await screen.findByText(/Your MSP sets these/)).toBeInTheDocument();
    expect(screen.queryByLabelText(/^Keep logs for/)).not.toBeInTheDocument();
  });
});

describe("the session wallpaper on the Remote access tab", () => {
  it.each(["/organizations/o1", "/sites/s1"])("is named at %s, with the link to change it", async (path) => {
    install(msp("device.remote_desktop"));
    renderApp(`${path}?tab=remote-access`);
    expect(await screen.findByText("Acme blue")).toBeInTheDocument();
    expect(screen.getByRole("link", { name: /Change it in Settings/ })).toHaveAttribute("href", "/settings?tab=session-wallpaper");
  });

  it("says when it is off and who changes it", async () => {
    install(viewer("org.manage", "device.remote_desktop"), { "GET /wallpaper/organizations/:id": ok({ design: "Acme blue", show: false }) });
    renderApp("/organizations/o1?tab=remote-access");
    expect(await screen.findByText(/keep their own wallpaper/)).toBeInTheDocument();
    expect(screen.getByText(/A platform administrator changes it/)).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: /Change it in Settings/ })).not.toBeInTheDocument();
  });

  it("is not asked for by a technician who may not be told", async () => {
    const server = install(viewer("device.remote_desktop"));
    renderApp("/organizations/o1?tab=remote-access");
    expect(await screen.findByRole("link", { name: "Credentials tab" })).toBeInTheDocument();
    expect(screen.queryByRole("heading", { name: "Session wallpaper" })).not.toBeInTheDocument();
    expect(server.callsTo("GET /wallpaper/organizations/:id")).toHaveLength(0);
  });
});
