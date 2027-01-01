import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import type { PatchFleet } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeHandler, type FakeReply } from "../../test/fakeApi";
import { org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// Patching at a site or a group (ADR-0143): jobs, alerts and the Overview's counts are asked for that place, what
// cannot narrow says so, a device opens inside Patching, and its settings are one link away.

const main = () => within(screen.getByRole("main"));

const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "patch.view"] });
const CONFIGURER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "patch.view", "patch.configure"] });

const EMPTY: PatchFleet = { devices: [], unmatched: [], truncated: false, errors: [] };

const FLEET: PatchFleet = {
  ...EMPTY,
  devices: [
    { deviceId: "d2", name: "DB-01", organizationId: "o1", organizationName: "Northwind Traders", siteId: "s1", siteName: "Head office", platform: "windows", link: "linked", canManage: false },
  ],
};

const COUNTS = { open: 2, acknowledged: 0, critical: 0, warning: 2, info: 0, capped: false };

function routes(session = VIEWER, extra: Record<string, FakeHandler | FakeReply> = {}) {
  return {
    ...baseRoutes(session),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /device-tree": ok({ groups: [{ id: "g1", siteId: "s1", organizationId: "o1", name: "Servers" }], devices: [] }),
    "GET /patching": ok({ configured: true }),
    "GET /patching/devices": ok(FLEET),
    "GET /patching/jobs": ok({ items: [], capped: false }),
    "GET /patching/alerts": ok({ items: [], capped: false }),
    "GET /patching/alerts/summary": ok(COUNTS),
    "GET /patching/updates": ok({ items: [], page: 1, pageSize: 50, totalCount: 0 }),
    ...extra,
  };
}

const SITE = "organizationId=o1&siteId=s1";
const GROUP = `${SITE}&groupId=g1`;

async function open(query: string) {
  renderApp(`/patching?${query}`);
  await screen.findByRole("main");
}

describe("Patching at a site or group", () => {
  it.each([
    ["site", SITE, null],
    ["group", GROUP, "g1"],
  ])("asks for the %s's jobs, alerts and counts", async (_, query, groupId) => {
    const server = installFakeApi(routes());
    await open(query);
    await waitFor(() => expect(server.callsTo("GET /patching/alerts/summary").length).toBeGreaterThan(0));
    await waitFor(() => expect(server.callsTo("GET /patching/jobs").length).toBeGreaterThan(0));
    for (const key of ["GET /patching/jobs", "GET /patching/alerts/summary"]) {
      expect(server.call(key).query.get("siteId")).toBe("s1");
      expect(server.call(key).query.get("groupId")).toBe(groupId);
    }
    // The counts' links keep the place.
    const link = await main().findByRole("link", { name: "Show alerts" });
    expect(link.getAttribute("href")).toBe(`/patching?tab=alerts&${query}`);
  });

  it.each(["jobs", "alerts"])("narrows the %s tab to the group", async (tab) => {
    const server = installFakeApi(routes());
    await open(`tab=${tab}&${GROUP}`);
    await waitFor(() => expect(server.callsTo(`GET /patching/${tab}`).length).toBeGreaterThan(0));
    const q = server.call(`GET /patching/${tab}`).query;
    expect([q.get("organizationId"), q.get("siteId"), q.get("groupId")]).toEqual(["o1", "s1", "g1"]);
    expect(main().queryByText(/counts updates/)).not.toBeInTheDocument();
  });

  it("says what the alerts leave out", async () => {
    installFakeApi(routes());
    await open(`tab=alerts&${SITE}`);
    expect(await main().findByText(/Alerts of the devices in this site\./)).toBeInTheDocument();
  });

  it("does not claim nothing is there when only part of the organization's list was searched", async () => {
    installFakeApi(routes(VIEWER, { "GET /patching/jobs": ok({ items: [], capped: true }), "GET /patching/alerts": ok({ items: [], capped: true }) }));
    await open(`tab=jobs&${SITE}`);
    expect(await main().findByText("None among the newest jobs")).toBeInTheDocument();
  });

  it("does the same for alerts", async () => {
    installFakeApi(routes(VIEWER, { "GET /patching/alerts": ok({ items: [], capped: true }) }));
    await open(`tab=alerts&${SITE}`);
    expect(await main().findByText("None among the first alerts")).toBeInTheDocument();
  });

  it("says that Updates shows the whole site of a group", async () => {
    installFakeApi(routes());
    await open(`tab=updates&${GROUP}`);
    expect(await main().findByText(/shows the whole site of the group you chose/)).toBeInTheDocument();
  });

  it("opens a device inside the Patching section", async () => {
    installFakeApi(routes());
    await open(`tab=devices&${SITE}`);
    expect((await main().findByRole("link", { name: "DB-01" })).getAttribute("href")).toBe("/patching/devices/d2");
  });

  it.each([
    ["organization", "organizationId=o1", "Patching settings", "/organizations/o1?tab=patching"],
    ["site", SITE, "Patching settings", "/sites/s1?tab=patching"],
    ["group", GROUP, "Site patching settings", "/sites/s1?tab=patching"],
  ])("links the %s to its patching settings for those who configure patching", async (_, query, name, href) => {
    installFakeApi(routes(CONFIGURER));
    await open(query);
    expect((await main().findByRole("link", { name })).getAttribute("href")).toBe(href);
  });

  it("offers no settings link without patch.configure", async () => {
    installFakeApi(routes());
    await open(SITE);
    expect(await main().findByRole("link", { name: "Show alerts" })).toBeInTheDocument();
    expect(main().queryByRole("link", { name: /patching settings/i })).not.toBeInTheDocument();
  });
});
