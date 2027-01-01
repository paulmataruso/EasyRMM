import { afterEach, describe, expect, it } from "vitest";
import { cleanup, fireEvent, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceAgent } from "../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes, type FakeRequest } from "../test/fakeApi";
import { device, org, site } from "../test/fixtures";
import { renderApp } from "../test/render";

// The tree is the same on every view (ADR-0069), and so is what a row offers: its menu and its Quick connect button
// depend on the row and on what the caller may do, never on the section the tree is shown in.

const SESSION = sessionView({
  permissions: ["org.view", "site.view", "site.manage", "device.view", "device.edit", "alert.view", "script.view", "script.run", "job.view", "patch.view", "automation.view", "software.manage"],
});
const AGENT: DeviceAgent = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: ["job.pwsh"], powerShell7: true };
const DB01 = device("d1", "DB-01", { agent: AGENT, canRunScripts: true, canReconnectRemote: true });
// No remote access on this one: nothing to connect to, wherever the tree is.
const KIOSK = device("d2", "KIOSK", { agent: AGENT, canRunScripts: true, remoteAgent: false });

function routes() {
  return {
    ...baseRoutes(SESSION),
    ...unreportedRoutes(),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /devices": ok({ items: [DB01, KIOSK] }),
    "GET /devices/:id": (r: FakeRequest) => ok([DB01, KIOSK].find((d) => d.id === r.params.id)),
    "GET /scripts": ok({ items: [] }),
    "GET /devices/:id/repair-plan": ok({ down: ["meshagent"], repairs: [], later: null, running: null, installPatching: false, summary: "The EasyRMM agent will restart MeshAgent." }),
    "GET /devices/:id/repairs": ok({ items: [] }),
    "GET /devices/:id/script-runs": ok({ items: [] }),
    "GET /alerts/devices": ok({ items: [] }),
    "GET /jobs": ok({ items: [] }),
    "GET /patching": ok({ configured: false }),
    "GET /audit": ok({ items: [] }),
    "GET /scheduled-tasks": ok({ items: [] }),
    "GET /automations": ok({ items: [] }),
    "GET /software/catalog": ok({ items: [] }),
    "GET /remote-access/status": ok({ address: "https://mesh.rmm.example.com", connected: true, lastSyncAt: "2026-11-01T09:59:00Z", devices: 2, devicesOnline: 2 }),
  };
}

const SECTIONS: [title: string, path: string][] = [
  ["Devices", "/devices"],
  ["Alerts", "/alerts"],
  ["Scripts", "/scripts"],
  ["Jobs", "/jobs"],
  ["Patching", "/patching"],
  ["Scheduled", "/scheduled"],
  ["Automations", "/automations"],
  ["Software", "/software"],
  ["Organizations", "/organizations"],
];

describe("a device's row in the tree", () => {
  afterEach(cleanup);

  it.each(SECTIONS)("offers the same menu and Quick connect on %s", async (title, path) => {
    const user = userEvent.setup();
    installFakeApi(routes());
    renderApp(path);

    const tree = await screen.findByRole("tree", { name: `${title}: organizations, sites, groups and devices` });
    const row = await within(tree).findByRole("treeitem", { name: /^DB-01/ });
    expect(within(row).getByRole("button", { name: "Quick connect to DB-01" })).toBeInTheDocument();
    expect(within(row).getByRole("button", { name: "Actions for DB-01" })).toBeInTheDocument();
    expect(row).toHaveAttribute("aria-haspopup", "menu");

    // The right-click menu: the same items in the same order, whatever the section.
    fireEvent.contextMenu(row);
    const menu = screen.getByRole("menu", { name: "Actions for DB-01" });
    expect(within(menu).getAllByRole("menuitem").map((el) => el.textContent)).toEqual(["Run script", "Repair", "Move to…", "Quick connect"]);

    // And Quick connect opens its panel here, without leaving the page.
    await user.click(within(menu).getByRole("menuitem", { name: "Quick connect" }));
    const panel = screen.getByRole("dialog", { name: "DB-01" });
    expect(within(panel).getByRole("button", { name: "Mesh Remote Desktop" })).toBeInTheDocument();
    expect(screen.getByTestId("location").textContent).toBe(path);
    await user.keyboard("{Escape}");

    // Repair opens the same dialog as the device page's button, here, without leaving the page.
    fireEvent.contextMenu(row);
    await user.click(within(screen.getByRole("menu", { name: "Actions for DB-01" })).getByRole("menuitem", { name: "Repair" }));
    const repair = await screen.findByRole("dialog", { name: "Repair DB-01" });
    expect(await within(repair).findByTestId("repair-plan")).toBeInTheDocument();
    await user.click(within(repair).getByRole("button", { name: "Cancel" }));
    expect(screen.getByTestId("location").textContent).toBe(path);

    // A device without remote access has the menu's other items and no Quick connect, here as anywhere.
    const kiosk = within(tree).getByRole("treeitem", { name: /^KIOSK/ });
    expect(within(kiosk).queryByRole("button", { name: /Quick connect/ })).not.toBeInTheDocument();
    fireEvent.contextMenu(kiosk);
    expect(within(screen.getByRole("menu", { name: "Actions for KIOSK" })).getAllByRole("menuitem").map((el) => el.textContent)).toEqual(["Run script", "Move to…"]);
  });
});
