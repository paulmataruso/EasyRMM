import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import type { Permission } from "../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../test/fakeApi";
import { device, org, site } from "../test/fixtures";
import { renderApp } from "../test/render";

const session = (...extra: Permission[]) => sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", ...extra] });

function routes(permissions: Permission[]) {
  return {
    ...baseRoutes(session(...permissions)),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /devices": ok({ items: [device("d1", "DB-01"), device("d2", "WEB-02"), device("d3", "FILE-03")] }),
    "GET /alerts/devices": ok({
      items: [
        { deviceId: "d1", organizationId: "o1", siteId: "s1", active: 3, critical: 1 },
        { deviceId: "d2", organizationId: "o1", siteId: "s1", active: 1, critical: 0 },
      ],
    }),
  };
}

const row = async (name: string) => (await screen.findByRole("link", { name })).closest("tr")!;

describe("the alert bubble beside a device's name", () => {
  it("counts active alerts, in the critical colour when one is critical, and links to them", async () => {
    const server = installFakeApi(routes(["alert.view"]));
    renderApp("/devices");
    const critical = await within(await row("DB-01")).findByRole("link", { name: "3 active alerts, 1 critical" });
    expect(critical).toHaveTextContent("3");
    expect(critical).toHaveAttribute("href", "/alerts?deviceId=d1");
    expect(critical).toHaveClass("bg-danger");
    const warning = within(await row("WEB-02")).getByRole("link", { name: "1 active alert" });
    expect(warning).toHaveClass("bg-warn-soft");
    expect(warning).not.toHaveClass("bg-danger");
    // Nothing beside a device without alerts.
    expect(within(await row("FILE-03")).queryByRole("link", { name: /active alert/ })).not.toBeInTheDocument();
    expect(server.callsTo("GET /alerts/devices")).toHaveLength(1);
  });

  it("is absent for those who may not see alerts", async () => {
    const server = installFakeApi(routes([]));
    renderApp("/devices");
    await row("DB-01");
    expect(screen.queryByRole("link", { name: /active alert/ })).not.toBeInTheDocument();
    expect(server.callsTo("GET /alerts/devices")).toHaveLength(0);
  });
});
