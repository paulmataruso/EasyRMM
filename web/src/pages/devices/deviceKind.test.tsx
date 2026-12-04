import { afterEach, describe, expect, it } from "vitest";
import { cleanup, fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Device } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView, unreportedRoutes, type FakeRequest } from "../../test/fakeApi";
import { device, org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// A device's kind (ADR-0053): set on the device page or from a row's menu, by someone with monitoring.manage there.

const SESSION = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "monitoring.manage", "alert.view", "script.view", "patch.view"] });
const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };

function routes(state: { d: Device }, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(SESSION),
    ...unreportedRoutes(),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /devices/:id": () => ok(state.d),
    "GET /devices": () => ok({ items: [state.d] }),
    "GET /alerts/devices": ok({ items: [] }),
    "GET /audit": ok({ items: [] }),
    "GET /scripts": ok({ items: [] }),
    "GET /jobs": ok({ items: [] }),
    "GET /patching": ok({ configured: false }),
    "GET /remote-access/status": ok({ address: "https://mesh.rmm.example.com", connected: true, lastSyncAt: "2026-11-01T09:59:00Z", devices: 1, devicesOnline: 1 }),
    ...extra,
  };
}

describe("a device's kind", () => {
  afterEach(cleanup);

  it("is set from the device page, and handed back to be worked out", async () => {
    const user = userEvent.setup();
    const state = { d: device("d1", "SRV-01", { platform: "linux", agent: AGENT, canSetKind: true, kind: "server", kindSet: false }) };
    const server = installFakeApi(
      routes(state, {
        "PUT /devices/:id/kind": (r: FakeRequest) => {
          const kind = (r.body as { kind: "server" | "workstation" | null }).kind;
          state.d = { ...state.d, kind: kind ?? "server", kindSet: kind !== null };
          return ok({ kind: state.d.kind });
        },
      }),
    );
    renderApp("/devices/d1");

    // The page says where the kind comes from.
    expect(await screen.findByText(/Server \(worked out\)/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Device kind…" }));
    const dialog = screen.getByRole("dialog", { name: "Kind of SRV-01" });
    expect(within(dialog).getByRole("radio", { name: /Work it out/ })).toBeChecked();
    await user.click(within(dialog).getByRole("radio", { name: /Workstation/ }));
    await user.click(within(dialog).getByRole("button", { name: "Save" }));

    await waitFor(() => expect(server.callsTo("PUT /devices/:id/kind")).toHaveLength(1));
    expect(server.call("PUT /devices/:id/kind").body).toEqual({ kind: "workstation" });
    expect(server.call("PUT /devices/:id/kind").params.id).toBe("d1");
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());

    // Set by someone now: the dialog opens on that choice, and Work it out clears it.
    await user.click(screen.getByRole("button", { name: "Device kind…" }));
    const again = screen.getByRole("dialog", { name: "Kind of SRV-01" });
    await waitFor(() => expect(within(again).getByRole("radio", { name: /Server/ })).not.toBeChecked());
    await user.click(within(again).getByRole("radio", { name: /Work it out/ }));
    await user.click(within(again).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PUT /devices/:id/kind")).toHaveLength(2));
    expect(server.calls.filter((c) => c.method === "PUT")[1]?.body).toEqual({ kind: null });
  });

  it("says why when the server refuses, and keeps the dialog open", async () => {
    const user = userEvent.setup();
    const state = { d: device("d1", "SRV-01", { platform: "linux", agent: AGENT, canSetKind: true, kind: "server" }) };
    installFakeApi(routes(state, { "PUT /devices/:id/kind": fail(404, "not_found", "That device does not exist.") }));
    renderApp("/devices/d1");
    await user.click(await screen.findByRole("button", { name: "Device kind…" }));
    const dialog = screen.getByRole("dialog", { name: "Kind of SRV-01" });
    await user.click(within(dialog).getByRole("radio", { name: /^Workstation/ }));
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    expect(await within(dialog).findByText(/does not exist/)).toBeInTheDocument();
  });

  it("is not offered to someone who may not set it", async () => {
    installFakeApi(routes({ d: device("d1", "SRV-01", { platform: "linux", agent: AGENT, canSetKind: false, kind: "server" }) }));
    renderApp("/devices/d1");
    expect(await screen.findByRole("heading", { name: "SRV-01" })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Device kind…" })).not.toBeInTheDocument();
  });

  it.each([
    ["Devices", "/devices"],
    ["Alerts", "/alerts"],
    ["Patching", "/patching"],
  ])("is in a row's right-click menu on %s, and returns focus to the row", async (title, path) => {
    const user = userEvent.setup();
    const state = { d: device("d1", "SRV-01", { platform: "linux", agent: AGENT, canSetKind: true, kind: "server", kindSet: true }) };
    const server = installFakeApi(
      routes(state, { "PUT /devices/:id/kind": ok({ kind: "workstation" }) }),
    );
    renderApp(path);
    const tree = await screen.findByRole("tree", { name: `${title}: organizations, sites, groups and devices` });
    const row = await within(tree).findByRole("treeitem", { name: /^SRV-01/ });

    fireEvent.contextMenu(row);
    const menu = screen.getByRole("menu", { name: "Actions for SRV-01" });
    await user.click(within(menu).getByRole("menuitem", { name: "Device kind…" }));
    const dialog = await screen.findByRole("dialog", { name: "Kind of SRV-01" });
    expect(within(dialog).getByRole("radio", { name: /^Server/ })).toBeChecked();
    await user.click(within(dialog).getByRole("radio", { name: /^Workstation/ }));
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PUT /devices/:id/kind")).toHaveLength(1));
    expect(server.call("PUT /devices/:id/kind").body).toEqual({ kind: "workstation" });
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
    expect(row).toHaveFocus();
  });

  it("is not in the menu of a row the person may not set it for", async () => {
    installFakeApi(routes({ d: device("d1", "SRV-01", { platform: "linux", agent: AGENT, canSetKind: false }) }));
    renderApp("/devices");
    const tree = await screen.findByRole("tree");
    const row = await within(tree).findByRole("treeitem", { name: /^SRV-01/ });
    fireEvent.contextMenu(row);
    const menu = screen.queryByRole("menu", { name: "Actions for SRV-01" });
    if (menu) expect(within(menu).queryByRole("menuitem", { name: "Device kind…" })).not.toBeInTheDocument();
  });
});
