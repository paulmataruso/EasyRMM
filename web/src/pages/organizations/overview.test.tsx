import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { alertEntry, device, org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// The summary tiles and cards of an organization's and a site's Overview: counted from what is stored, each linking to
// where the detail is, and absent for whoever may not see them.

const DEVICES = [
  device("d1", "DC01", { kind: "server", platform: "windows", online: true }),
  device("d2", "PC02", { kind: "workstation", platform: "windows", online: false }),
];
const ASSET = { id: "a1", name: "Front desk laptop", kind: "computer", deviceId: null, warrantyExpiry: "2027-01-20", warrantyState: "expiring" };
const EVERYTHING = sessionView({
  isSuperAdmin: false,
  permissions: ["org.view", "site.view", "device.view", "alert.view", "patch.view", "doc.view"],
});
const BARE = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view"] });

const endpoint = (complianceStatus: string, missing: number) => ({
  complianceStatus,
  missingRequiredCount: missing,
  failedCount: 0,
  rebootPending: false,
  knownExploitedMissingCount: 0,
});

function routes(session: ReturnType<typeof sessionView>) {
  return {
    ...baseRoutes(session),
    ...unreportedRoutes(),
    "GET /patching": ok({ configured: true }),
    "GET /patching/scope": ok({ organizationId: "o1", organizationName: "Northwind Traders", siteId: null, siteName: "", devices: 0, byPlatform: [], skipped: [], canManage: false }),
    "GET /patching/devices": ok({ devices: [{ deviceId: "d1", endpoint: endpoint("Compliant", 0) }, { deviceId: "d2", endpoint: endpoint("MissingUpdates", 3) }], unmatched: [], truncated: false, errors: [] }),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /organizations/:id": ok(org("o1", "Northwind Traders")),
    "GET /sites/:id": ok(site("s1", "o1", "Head office")),
    "GET /organizations/:id/sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /organizations/:id/contacts": ok({ items: [] }),
    "GET /sites/:id/device-groups": ok({ items: [] }),
    "GET /sites/:id/places": ok({ items: [] }),
    "GET /organizations/:id/assets": (r: { query: URLSearchParams }) =>
      ok(r.query.get("warranty") === "expiring" ? { items: [ASSET], total: 1 } : { items: [], total: 0 }),
    "GET /devices": ok({ items: DEVICES }),
    "GET /alerts": ok({ items: [alertEntry("al1", "Disk almost full", { deviceId: "d1", deviceName: "DC01", severity: "critical" })] }),
    "GET /audit": ok({ items: [] }),
  } as Parameters<typeof installFakeApi>[0];
}

const summary = async () => within(await screen.findByRole("group", { name: "Summary" }));

describe("an Overview's summary and cards", () => {
  it("counts the organization's computers, alerts, patching and warranties, each linking to the detail", async () => {
    installFakeApi(routes(EVERYTHING));
    renderApp("/organizations/o1");
    const tiles = await summary();
    expect(await tiles.findByText("1 online · 1 offline")).toBeInTheDocument();
    expect(await tiles.findByText("1 critical, on 1 device")).toBeInTheDocument();
    expect(await tiles.findByText("50%")).toBeInTheDocument();
    expect(await tiles.findByText("Warranties ending")).toBeInTheDocument();
    expect(tiles.getByRole("link", { name: "View devices" })).toHaveAttribute("href", "/devices?organizationId=o1");
    expect(tiles.getByRole("link", { name: "View alerts" })).toHaveAttribute("href", "/alerts?organizationId=o1");
    expect(tiles.getByRole("link", { name: "View patching" })).toHaveAttribute("href", "/patching?tab=devices&organizationId=o1");
    expect(tiles.getByRole("link", { name: "View assets" })).toHaveAttribute("href", "/organizations/o1?tab=assets&warranty=expiring");
    expect(screen.getByRole("link", { name: "Disk almost full on DC01, details" })).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "1 offline" })).toHaveAttribute("href", "/devices?status=offline&organizationId=o1");
    expect(screen.getByRole("list", { name: "Warranties ending" })).toHaveTextContent("Front desk laptop");
  });

  it("narrows the site's Overview to the site", async () => {
    const api = installFakeApi(routes(EVERYTHING));
    renderApp("/sites/s1");
    const tiles = await summary();
    expect(await tiles.findByRole("link", { name: "View devices" })).toHaveAttribute("href", "/devices?organizationId=o1&siteId=s1");
    expect((await tiles.findByRole("link", { name: "View assets" })).getAttribute("href")).toBe("/sites/s1?tab=assets&warranty=expiring");
    expect(api.callsTo("GET /devices").some((c) => c.query.get("siteId") === "s1")).toBe(true);
  });

  it("shows no tile or card, and asks for nothing, that the viewer may not see", async () => {
    const api = installFakeApi(routes(BARE));
    renderApp("/organizations/o1");
    await screen.findByRole("link", { name: "Head office" });
    expect(screen.queryByText("Active alerts")).toBeNull();
    expect(screen.queryByText("Warranties ending")).toBeNull();
    expect(screen.queryByRole("heading", { name: "Devices" })).toBeNull();
    expect(screen.queryByRole("heading", { name: "Patching" })).toBeNull();
    expect(api.callsTo("GET /patching/devices")).toHaveLength(0);
    expect(api.callsTo("GET /organizations/:id/assets")).toHaveLength(0);
  });

  it("opens the asset list already filtered from the warranty link", async () => {
    const api = installFakeApi(routes(EVERYTHING));
    renderApp("/organizations/o1?tab=assets&warranty=expiring");
    expect(await screen.findByLabelText("Warranty")).toHaveValue("expiring");
    expect(api.callsTo("GET /organizations/:id/assets").every((c) => c.query.get("warranty") === "expiring")).toBe(true);
  });
});
