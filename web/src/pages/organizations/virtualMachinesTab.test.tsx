import { describe, expect, it } from "vitest";
import { fireEvent, screen, waitFor, within } from "@testing-library/react";
import type { GuestLink } from "../devices/modules/hyperv/links/links";
import { baseRoutes, installFakeApi, noContent, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// The Virtual machines tab of an organization and a site, and the answer to a proposal (ADR-0099 section 7).

function link(over: Partial<GuestLink> = {}): GuestLink {
  return {
    hostId: "h1", hostName: "HV-1", organizationId: "o1", siteId: "s1", vmId: "11111111-1111-4111-8111-111111111111", vmName: "web-01", state: "running",
    linkState: "none", guest: null, candidates: [], decidedAt: null, seenAt: "2026-12-07T06:00:00Z", ...over,
  };
}

const MANAGER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view", "hyperv.manage"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view"] });

function routes(items: GuestLink[], session = MANAGER, extra: Record<string, ReturnType<typeof ok>> = {}) {
  return {
    ...baseRoutes(session),
    ...unreportedRoutes(),
    "GET /patching/scope": ok({ organizationId: "o1", organizationName: "Northwind Traders", siteId: null, siteName: "", devices: 0, byPlatform: [], skipped: [], canManage: false }),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /organizations/:id": ok(org("o1", "Northwind Traders")),
    "GET /sites/:id": ok(site("s1", "o1", "Head office")),
    "GET /organizations/:id/sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /patching": ok({ configured: false }),
    "GET /audit": ok({ items: [] }),
    "GET /organizations/:id/hyperv/vms": ok({ items, truncated: false }),
    "GET /hyperv/hosts/:id/guests": ok({ items }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("the Virtual machines tab", () => {
  it("lists the machines with their links, and asks for the site's own at a site", async () => {
    const api = installFakeApi(routes([
      link({ linkState: "linked", guest: { id: "d1", name: "WEB-01" } }),
      link({ vmId: "22222222-2222-4222-8222-222222222222", vmName: "db-01", state: "off", linkState: "proposed", candidates: [{ id: "d2", name: "db-pc", evidence: ["serial"] }] }),
      link({ vmId: "33333333-3333-4333-8333-333333333333", vmName: "lab-01" }),
    ]));
    renderApp("/organizations/o1?tab=virtual-machines");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("web-01")).toBeInTheDocument();
    expect(main.getByText("WEB-01")).toBeInTheDocument();
    expect(main.getByText("Proposed")).toBeInTheDocument();
    expect(main.getAllByText("HV-1")).toHaveLength(3);
    expect(api.callsTo("GET /organizations/:id/hyperv/vms")[0]?.query.get("siteId")).toBeNull();
  });

  it("shows the site's tab with its own site", async () => {
    const api = installFakeApi(routes([link()]));
    renderApp("/sites/s1?tab=virtual-machines");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("web-01")).toBeInTheDocument();
    await waitFor(() => expect(api.callsTo("GET /organizations/:id/hyperv/vms")[0]?.query.get("siteId")).toBe("s1"));
  });

  it("says so when there are no machines", async () => {
    installFakeApi(routes([]));
    renderApp("/organizations/o1?tab=virtual-machines");
    expect(await screen.findByText("No virtual machines yet")).toBeInTheDocument();
    // Nothing explains which hosts are shown: the list is the list.
    expect(screen.queryByText(/show here once a host has reported them/)).toBeNull();
  });

  it("carries no note about which machines it shows, even when the list was cut short", async () => {
    installFakeApi(routes([link()], MANAGER, { "GET /organizations/:id/hyperv/vms": ok({ items: [link()], truncated: true }) }));
    renderApp("/organizations/o1?tab=virtual-machines");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("web-01")).toBeInTheDocument();
    expect(main.queryByText(/Only the first virtual machines are shown/)).toBeNull();
  });

  it("opens the row menu with a right-click, and offers the link only to a person who may manage", async () => {
    installFakeApi(routes([link()], VIEWER));
    renderApp("/organizations/o1?tab=virtual-machines");
    const main = within(await screen.findByRole("main"));
    fireEvent.contextMenu((await main.findByText("web-01")).closest("tr") as HTMLElement);
    const menu = await screen.findByRole("menu");
    expect(within(menu).getByRole("menuitem", { name: "Open on its host" })).toBeInTheDocument();
    expect(within(menu).queryByRole("menuitem", { name: /EasyRMM device/ })).toBeNull();
  });

  it("answers a proposal: the computer is picked by the person and the answer is sent", async () => {
    const proposed = link({
      linkState: "proposed",
      candidates: [{ id: "d1", name: "WEB-01", evidence: ["serial", "mac"] }, { id: "d2", name: "web-old", evidence: ["mac"] }],
    });
    const api = installFakeApi(routes([proposed], MANAGER, { "POST /hyperv/hosts/:id/vms/:vm/guest-link": noContent as never }));
    renderApp("/organizations/o1?tab=virtual-machines");
    const main = within(await screen.findByRole("main"));
    fireEvent.click(await main.findByRole("button", { name: "Actions for web-01" }));
    fireEvent.click(await screen.findByRole("menuitem", { name: "EasyRMM device…" }));
    const dialog = within(await screen.findByRole("dialog"));
    expect(await dialog.findByText("Same BIOS serial number and same network adapter address")).toBeInTheDocument();
    expect(dialog.getByText(/never links by itself/)).toBeInTheDocument();
    fireEvent.click(dialog.getByLabelText(/web-old/));
    fireEvent.click(dialog.getByRole("button", { name: "Link" }));
    await waitFor(() => expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/guest-link")).toHaveLength(1));
    expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/guest-link")[0]?.body).toEqual({ decision: "link", guestDeviceId: "d2" });
  });

  it("keeps a refusal and ends a link", async () => {
    const api = installFakeApi(routes(
      [link({ linkState: "proposed", candidates: [{ id: "d1", name: "WEB-01", evidence: ["serial"] }] })],
      MANAGER,
      { "POST /hyperv/hosts/:id/vms/:vm/guest-link": noContent as never },
    ));
    renderApp("/organizations/o1?tab=virtual-machines");
    const main = within(await screen.findByRole("main"));
    fireEvent.click(await main.findByRole("button", { name: "Actions for web-01" }));
    fireEvent.click(await screen.findByRole("menuitem", { name: "EasyRMM device…" }));
    const dialog = within(await screen.findByRole("dialog"));
    fireEvent.click(await dialog.findByRole("button", { name: "Not this device" }));
    await waitFor(() => expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/guest-link")).toHaveLength(1));
    expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/guest-link")[0]?.body).toEqual({ decision: "refuse", guestDeviceId: "d1" });
  });

  it("offers Unlink for a linked machine", async () => {
    const api = installFakeApi(routes(
      [link({ linkState: "linked", guest: { id: "d1", name: "WEB-01" } })],
      MANAGER,
      { "POST /hyperv/hosts/:id/vms/:vm/guest-link": noContent as never },
    ));
    renderApp("/organizations/o1?tab=virtual-machines");
    const main = within(await screen.findByRole("main"));
    fireEvent.click(await main.findByRole("button", { name: "Actions for web-01" }));
    fireEvent.click(await screen.findByRole("menuitem", { name: "EasyRMM device…" }));
    const dialog = within(await screen.findByRole("dialog"));
    fireEvent.click(await dialog.findByRole("button", { name: "Unlink" }));
    await waitFor(() => expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/guest-link")).toHaveLength(1));
    expect(api.callsTo("POST /hyperv/hosts/:id/vms/:vm/guest-link")[0]?.body).toEqual({ decision: "unlink" });
  });
});
