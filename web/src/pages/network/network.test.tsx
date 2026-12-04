import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { InternetConnection, IpAssignment, Subnet, SubnetDevice, Vlan } from "../../api/networkTypes";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const DOC = ["org.view", "org.manage", "site.view", "site.manage", "doc.view", "doc.manage"] as const;
const NORTHWIND = org("o1", "Northwind Traders", { canManageDocumentation: true });
const HQ = site("s1", "o1", "Head office", { canManageDocumentation: true });
const WH = site("s2", "o1", "Warehouse", { canManageDocumentation: false });

const vlan = (id: string, number: number, name: string, extra: Partial<Vlan> = {}): Vlan => ({
  id, organizationId: "o1", siteId: "s1", siteName: "Head office", number, name, notes: "", canManage: true, ...extra,
});
const subnet = (id: string, cidr: string, extra: Partial<Subnet> = {}): Subnet => ({
  id, organizationId: "o1", siteId: "s1", siteName: "Head office", cidr, name: "", vlanId: null, vlanNumber: null, gateway: null, dnsServers: [],
  addressing: "static", dhcpRangeStart: null, dhcpRangeEnd: null, dhcpServerAssetId: null, dhcpServerNote: "", notes: "", assigned: 0, canManage: true, ...extra,
});
const assignment = (id: string, address: string, extra: Partial<IpAssignment> = {}): IpAssignment => ({
  id, organizationId: "o1", siteId: "s1", subnetId: "n1", subnetCidr: "192.168.10.0/24", address, kind: "static", assetId: null, description: "Office printer", notes: "", canManage: true, ...extra,
});
const link = (extra: Partial<InternetConnection> = {}): InternetConnection => ({
  assetId: "a1", assetName: "Fibre line", siteId: "s1", siteName: "Head office", provider: "Example Telecom", circuitId: "CKT-1", accountNumber: "12345",
  bandwidthDownKbps: 500_000, bandwidthUpKbps: 100_000, staticAddresses: ["203.0.113.10"], contractEnd: "2028-03-31", canManage: true, ...extra,
});

const routes = (permissions: readonly string[] = DOC) => ({
  ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...permissions] as never })),
  "GET /organizations/:id": ok(NORTHWIND),
  "GET /organizations/:id/sites": ok({ items: [HQ, WH] }),
  "GET /organizations/:id/contacts": ok({ items: [] }),
  "GET /organizations/:id/vlans": ok({ items: [vlan("v1", 10, "Servers"), vlan("v2", 20, "Guests", { siteId: "s2", siteName: "Warehouse", canManage: false })] }),
  "GET /organizations/:id/subnets": ok({
    items: [
      subnet("n1", "192.168.10.0/24", { name: "Servers", vlanId: "v1", vlanNumber: 10, vlanName: "Servers", gateway: "192.168.10.1", addressing: "dhcp", dhcpRangeStart: "192.168.10.100", dhcpRangeEnd: "192.168.10.200", dhcpServerNote: "the firewall", assigned: 1 }),
    ],
  }),
  "GET /organizations/:id/ip-assignments": ok({ items: [assignment("p1", "192.168.10.20")] }),
  "GET /organizations/:id/internet-connections": ok({ items: [link()] }),
  "GET /organizations/:id/assets": ok({ items: [], total: 0 }),
  "GET /audit": ok({ items: [] }),
});

describe("the Network tab", () => {
  it("shows what is documented at every site, with the site beside each row", async () => {
    installFakeApi(routes());
    renderApp("/organizations/o1?tab=network");
    const vlans = await screen.findByRole("table", { name: "VLANs" });
    expect(within(vlans).getAllByRole("row")).toHaveLength(3);
    expect(within(vlans).getByText("Warehouse")).toBeInTheDocument();
    // A VLAN at a site the viewer cannot change has no actions.
    expect(within(vlans).getAllByRole("button", { name: /^Edit VLAN/ })).toHaveLength(1);
    const subnets = screen.getByRole("table", { name: "Subnets" });
    expect(within(subnets).getByText("192.168.10.0/24")).toBeInTheDocument();
    expect(within(subnets).getByText(/DHCP 192.168.10.100 to 192.168.10.200/)).toBeInTheDocument();
    expect(within(subnets).getByText("Server: the firewall")).toBeInTheDocument();
    const addresses = screen.getByRole("table", { name: "Assigned addresses" });
    expect(within(addresses).getByText("Office printer")).toBeInTheDocument();
    const links = screen.getByRole("table", { name: "Internet connections" });
    expect(within(links).getByText("500 Mbit/s down, 100 Mbit/s up")).toBeInTheDocument();
    expect(within(links).getByText("203.0.113.10")).toBeInTheDocument();
  });

  it("lists the managed devices in a subnet from their reports", async () => {
    const user = userEvent.setup();
    const devices: SubnetDevice[] = [{ deviceId: "d1", name: "srv1", siteId: "s1", siteName: "Head office", interface: "eth0", mac: "aa", addresses: ["192.168.10.5"], gateways: ["192.168.10.1"], dnsServers: ["192.168.10.2"], reportedAt: "2026-12-01T10:00:00Z" }];
    const server = installFakeApi({ ...routes(), "GET /subnets/:id/devices": ok({ items: devices }) });
    renderApp("/organizations/o1?tab=network");
    await user.click(await screen.findByRole("button", { name: "Show devices in 192.168.10.0/24" }));
    const list = await screen.findByRole("list", { name: "Devices in 192.168.10.0/24" });
    expect(list).toHaveTextContent("srv1 eth0: 192.168.10.5 · gateway 192.168.10.1 · DNS 192.168.10.2");
    expect(within(list).getByRole("link", { name: "srv1" })).toHaveAttribute("href", "/devices/d1");
    expect(server.call("GET /subnets/:id/devices").params.id).toBe("n1");
  });

  it("adds a VLAN at a chosen site, and shows the server's refusal", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "POST /organizations/:id/vlans": fail(409, "vlan_exists", "This site already has a VLAN with that number."),
    });
    renderApp("/organizations/o1?tab=network");
    await user.click(await screen.findByRole("button", { name: "Add a VLAN" }));
    const form = await screen.findByRole("dialog", { name: "Add a VLAN" });
    // Only sites the viewer may change are offered; one site needs no choice.
    expect(within(form).queryByLabelText("Site")).not.toBeInTheDocument();
    await user.type(within(form).getByLabelText(/^VLAN number/), "10");
    await user.type(within(form).getByLabelText(/^Name/), "Servers again");
    await user.click(within(form).getByRole("button", { name: "Save" }));
    expect(await within(form).findByText("This site already has a VLAN with that number.")).toBeInTheDocument();
    expect(server.call("POST /organizations/:id/vlans").body).toEqual({ siteId: "s1", number: 10, name: "Servers again", notes: "" });
  });

  it("saves a DHCP subnet with its range and DNS servers", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "GET /organizations/:id/vlans": ok({ items: [vlan("v1", 10, "Servers")] }),
      "POST /organizations/:id/subnets": (r) => ({ status: 201, body: subnet("n9", (r.body as { cidr: string }).cidr) }),
    });
    renderApp("/organizations/o1?tab=network");
    await user.click(await screen.findByRole("button", { name: "Add a subnet" }));
    const form = await screen.findByRole("dialog", { name: "Add a subnet" });
    await user.type(within(form).getByLabelText(/^Network/), "10.20.0.0/24");
    await user.type(within(form).getByLabelText("Gateway"), "10.20.0.1");
    await user.type(within(form).getByLabelText("DNS servers"), "10.20.0.2, 1.1.1.1");
    await user.selectOptions(within(form).getByLabelText("Addresses are given"), "dhcp");
    await user.type(within(form).getByLabelText("DHCP range starts"), "10.20.0.100");
    await user.type(within(form).getByLabelText("DHCP range ends"), "10.20.0.200");
    await user.type(within(form).getByLabelText("Or the DHCP server in words"), "the firewall");
    await user.click(within(form).getByRole("button", { name: "Save" }));
    expect(await screen.findByText("Subnet saved.")).toBeInTheDocument();
    expect(server.call("POST /organizations/:id/subnets").body).toMatchObject({
      siteId: "s1", cidr: "10.20.0.0/24", gateway: "10.20.0.1", dnsServers: ["10.20.0.2", "1.1.1.1"], addressing: "dhcp",
      dhcpRangeStart: "10.20.0.100", dhcpRangeEnd: "10.20.0.200", dhcpServerNote: "the firewall", vlanId: null,
    });
  });

  it("assigns an address and releases one", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "POST /organizations/:id/ip-assignments": { status: 201, body: assignment("p2", "192.168.10.30") },
      "DELETE /ip-assignments/:id": noContent,
    });
    renderApp("/organizations/o1?tab=network");
    await user.click(await screen.findByRole("button", { name: "Assign an address" }));
    const form = await screen.findByRole("dialog", { name: "Assign an address" });
    await user.type(within(form).getByLabelText(/^Address/), "192.168.10.30");
    await user.selectOptions(within(form).getByLabelText("Kind"), "reserved");
    await user.type(within(form).getByLabelText("What has it"), "Spare");
    await user.click(within(form).getByRole("button", { name: "Save" }));
    expect(await screen.findByText("Address saved.")).toBeInTheDocument();
    expect(server.call("POST /organizations/:id/ip-assignments").body).toMatchObject({ subnetId: "n1", address: "192.168.10.30", kind: "reserved", assetId: null, description: "Spare" });

    await user.click(screen.getByRole("button", { name: "Delete 192.168.10.20" }));
    const confirm = await screen.findByRole("dialog", { name: "Delete address" });
    await user.click(within(confirm).getByRole("button", { name: "Delete address" }));
    await waitFor(() => expect(server.call("DELETE /ip-assignments/:id").params.id).toBe("p1"));
  });

  it("records the built-in fields of an internet connection, in Mbit/s", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(), "PUT /assets/:id/internet-connection": ok(link()) });
    renderApp("/organizations/o1?tab=network");
    await user.click(await screen.findByRole("button", { name: "Edit Fibre line" }));
    const form = await screen.findByRole("dialog", { name: "Edit Fibre line" });
    await user.clear(within(form).getByLabelText("Download (Mbit/s)"));
    await user.type(within(form).getByLabelText("Download (Mbit/s)"), "1000");
    await user.clear(within(form).getByLabelText("Static addresses"));
    await user.type(within(form).getByLabelText("Static addresses"), "203.0.113.10, 203.0.113.11");
    await user.click(within(form).getByRole("button", { name: "Save" }));
    expect(await screen.findByText("Internet connection saved.")).toBeInTheDocument();
    expect(server.call("PUT /assets/:id/internet-connection").body).toEqual({
      provider: "Example Telecom", circuitId: "CKT-1", accountNumber: "12345", bandwidthDownKbps: 1_000_000, bandwidthUpKbps: 100_000,
      staticAddresses: ["203.0.113.10", "203.0.113.11"], contractEnd: "2028-03-31",
    });
  });

  it("offers a reader no way to change anything", async () => {
    installFakeApi({
      ...routes(["org.view", "site.view", "doc.view"]),
      "GET /organizations/:id/sites": ok({ items: [{ ...HQ, canManageDocumentation: false }] }),
      "GET /organizations/:id/vlans": ok({ items: [vlan("v1", 10, "Servers", { canManage: false })] }),
      "GET /organizations/:id/subnets": ok({ items: [subnet("n1", "10.0.0.0/24", { canManage: false })] }),
      "GET /organizations/:id/ip-assignments": ok({ items: [assignment("p1", "10.0.0.5", { canManage: false })] }),
      "GET /organizations/:id/internet-connections": ok({ items: [link({ canManage: false })] }),
    });
    renderApp("/organizations/o1?tab=network");
    await screen.findByRole("table", { name: "VLANs" });
    expect(screen.queryByRole("button", { name: /^(Add a|Assign|Edit (VLAN|10\.|Fibre)|Delete)/ })).not.toBeInTheDocument();
  });

  it("shows only the site's own network on a site's page", async () => {
    const server = installFakeApi({ ...routes(), "GET /sites/:id": ok(HQ) });
    renderApp("/sites/s1?tab=network");
    await screen.findByRole("table", { name: "VLANs" });
    expect(server.call("GET /organizations/:id/vlans").query.get("siteId")).toBe("s1");
    expect(screen.queryByRole("columnheader", { name: "Site" })).not.toBeInTheDocument();
  });
});
