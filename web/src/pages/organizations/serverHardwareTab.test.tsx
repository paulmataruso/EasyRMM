import { describe, expect, it } from "vitest";
import { fireEvent, screen, waitFor, within } from "@testing-library/react";
import type { Bmc, SiteBmcs } from "../../api/bmcTypes";
import { baseRoutes, installFakeApi, noContent, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// The Server hardware tab of a site and the controller card on a computer's Hardware tab (ADR-0098).

const PIN = "a1".repeat(32);
const NEWPIN = "b2".repeat(32);

function bmc(over: Partial<Bmc> = {}): Bmc {
  return {
    id: "b1", siteId: "s1", name: "Rack 1 iDRAC", address: "10.0.0.5", credentialId: "c1", deviceId: "d1", deviceName: "srv-1", agentless: false, pin: PIN, seen: PIN, pinChanged: false,
    readAt: "2026-12-04T10:00:00Z", state: "read", reason: "", detail: "", model: "PowerEdge R740", powerState: "On", health: "OK",
    items: [{ kind: "psu", label: "PSU 1", state: "healthy" }, { kind: "sensor", label: "Inlet temp", state: "failing", detail: "92 C is over the limit" }],
    events: [{ severity: "critical", created: "2026-12-04T09:00:00Z", message: "Fan 2 failed" }], route: "redfish", ...over,
  };
}

const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });

function routes(view: SiteBmcs, extra: Record<string, ReturnType<typeof ok>> = {}) {
  return {
    ...baseRoutes(VIEWER),
    ...unreportedRoutes(),
    "GET /patching/scope": ok({ organizationId: "o1", organizationName: "Northwind Traders", siteId: null, siteName: "", devices: 0, byPlatform: [], skipped: [], canManage: false }),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /organizations/:id": ok(org("o1", "Northwind Traders")),
    "GET /sites/:id": ok(site("s1", "o1", "Head office")),
    "GET /patching": ok({ configured: false }),
    "GET /audit": ok({ items: [] }),
    "GET /devices": ok({ items: [{ id: "d1", name: "srv-1", agent: { version: "1" } }, { id: "d2", name: "reader-pc", agent: { version: "1" } }, { id: "d3", name: "no-agent", agent: null }] }),
    "GET /credentials": ok({ items: [{ id: "c1", name: "iDRAC account", kind: "bmc" }, { id: "c2", name: "Firewall", kind: "login" }] }),
    "GET /sites/:id/bmcs": ok(view),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("the Server hardware tab", () => {
  it("lists the controllers with their state and opens the reading", async () => {
    installFakeApi(routes({ readerDeviceId: "d2", readerName: "reader-pc", canManage: false, items: [bmc(), bmc({ id: "b2", name: "Spare", deviceId: "d9", deviceName: "10.0.0.6", agentless: true, pin: "", seen: "", state: "", readAt: null, items: [], events: [] })] }));
    renderApp("/sites/s1?tab=server-hardware");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByRole("link", { name: "srv-1" })).toHaveAttribute("href", "/devices/d1");
    expect(main.getByRole("link", { name: "10.0.0.6" })).toHaveAttribute("href", "/devices/d9");
    expect(main.getByText("server record, no agent")).toBeInTheDocument();
    expect(main.getByText("Not read yet")).toBeInTheDocument();
    expect(main.getByText(/Reader:/)).toBeInTheDocument();
    // A person who may not manage sees no way to change anything.
    expect(main.queryByRole("button", { name: /Add a controller/ })).toBeNull();
    expect(main.queryByRole("button", { name: /Edit Rack 1 iDRAC/ })).toBeNull();
    fireEvent.click(main.getByRole("button", { name: "Rack 1 iDRAC" }));
    expect(await main.findByText("Fan 2 failed")).toBeInTheDocument();
    expect(main.getByText("PSU 1")).toBeInTheDocument();
    expect(main.getByText(/92 C is over the limit/)).toBeInTheDocument();
    expect(main.getByText(/read through Redfish/)).toBeInTheDocument();
  });

  it("shows the pinned certificate's change and resets the pin with a confirmation", async () => {
    const api = installFakeApi(routes(
      { readerDeviceId: "d2", readerName: "reader-pc", canManage: true, items: [bmc({ seen: NEWPIN, pinChanged: true, state: "unknown", reason: "bad_checksum", items: [], events: [] })] },
      { "POST /bmcs/:id/pin/reset": ok(bmc()) },
    ));
    renderApp("/sites/s1?tab=server-hardware");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("Certificate changed")).toBeInTheDocument();
    fireEvent.click(main.getByRole("button", { name: "Rack 1 iDRAC" }));
    expect(await main.findByText(/certificate changed/i, { selector: "h3, p, div" })).toBeInTheDocument();
    fireEvent.click(main.getByRole("button", { name: "Reset the certificate pin of Rack 1 iDRAC" }));
    const dialog = await screen.findByRole("dialog");
    fireEvent.click(within(dialog).getByRole("button", { name: "Reset the pin" }));
    await waitFor(() => expect(api.callsTo("POST /bmcs/:id/pin/reset")).toHaveLength(1));
  });

  it("nominates the reader from the site's computers that have an agent", async () => {
    const api = installFakeApi(routes(
      { readerDeviceId: null, readerName: "", canManage: true, items: [] },
      { "PUT /sites/:id/bmc-reader": noContent as never },
    ));
    renderApp("/sites/s1?tab=server-hardware");
    const main = within(await screen.findByRole("main"));
    const select = await main.findByLabelText("Computer");
    expect(within(select).queryByRole("option", { name: "no-agent" })).toBeNull();
    fireEvent.change(select, { target: { value: "d2" } });
    fireEvent.click(main.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(api.callsTo("PUT /sites/:id/bmc-reader")).toHaveLength(1));
    expect(api.callsTo("PUT /sites/:id/bmc-reader")[0]?.body).toEqual({ deviceId: "d2" });
  });

  it("adds a controller with a new account, linked to a computer", async () => {
    const api = installFakeApi(routes(
      { readerDeviceId: "d2", readerName: "reader-pc", canManage: true, items: [] },
      { "POST /sites/:id/bmcs": { status: 201, body: bmc() } as never },
    ));
    renderApp("/sites/s1?tab=server-hardware");
    const main = within(await screen.findByRole("main"));
    fireEvent.click(await main.findByRole("button", { name: /Add a controller/ }));
    const dialog = within(await screen.findByRole("dialog"));
    const add = dialog.getByRole("button", { name: "Add controller" });
    expect(add).toBeDisabled();
    fireEvent.change(dialog.getByLabelText(/^Name/), { target: { value: "Rack 1 iDRAC" } });
    fireEvent.change(dialog.getByLabelText(/^Address/), { target: { value: "10.0.0.5" } });
    fireEvent.change(dialog.getByLabelText("Computer"), { target: { value: "d1" } });
    fireEvent.change(dialog.getByLabelText(/^User name/), { target: { value: "readonly" } });
    fireEvent.change(dialog.getByLabelText(/^Password/), { target: { value: "pw" } });
    expect(add).toBeEnabled();
    fireEvent.click(add);
    await waitFor(() => expect(api.callsTo("POST /sites/:id/bmcs")).toHaveLength(1));
    expect(api.callsTo("POST /sites/:id/bmcs")[0]?.body).toEqual({
      name: "Rack 1 iDRAC", address: "10.0.0.5", deviceId: "d1", credentialId: null, username: "readonly", password: "pw",
    });
  });

  it("offers only controller accounts for an existing account, and then asks for no password", async () => {
    const api = installFakeApi(routes(
      { readerDeviceId: "d2", readerName: "reader-pc", canManage: true, items: [] },
      { "POST /sites/:id/bmcs": { status: 201, body: bmc() } as never },
    ));
    renderApp("/sites/s1?tab=server-hardware");
    const main = within(await screen.findByRole("main"));
    fireEvent.click(await main.findByRole("button", { name: /Add a controller/ }));
    const dialog = within(await screen.findByRole("dialog"));
    const account = await dialog.findByLabelText("Account");
    await within(account).findByRole("option", { name: "iDRAC account" });
    expect(within(account).queryByRole("option", { name: "Firewall" })).toBeNull();
    fireEvent.change(account, { target: { value: "c1" } });
    expect(dialog.queryByLabelText(/^Password/)).toBeNull();
    fireEvent.change(dialog.getByLabelText(/^Name/), { target: { value: "Spare" } });
    fireEvent.change(dialog.getByLabelText(/^Address/), { target: { value: "10.0.0.6" } });
    fireEvent.click(dialog.getByRole("button", { name: "Add controller" }));
    await waitFor(() => expect(api.callsTo("POST /sites/:id/bmcs")).toHaveLength(1));
    expect(api.callsTo("POST /sites/:id/bmcs")[0]?.body).toMatchObject({ credentialId: "c1", deviceId: null, username: "", password: "" });
  });
});

describe("the controller card on a computer's Hardware tab", () => {
  it("shows the linked controller's reading and its event log", async () => {
    installFakeApi({
      ...routes({ readerDeviceId: null, readerName: "", canManage: false, items: [] }),
      "GET /devices/:id/bmc": ok({ items: [bmc()] }),
    } as never);
    const { BmcCard } = await import("../devices/BmcCard");
    const { render } = await import("@testing-library/react");
    const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <BmcCard deviceId="d1" />
      </QueryClientProvider>,
    );
    expect(await screen.findByText("Management controller: Rack 1 iDRAC")).toBeInTheDocument();
    expect(screen.getByText("Fan 2 failed")).toBeInTheDocument();
    expect(screen.getByText("PowerEdge R740")).toBeInTheDocument();
  });
});
