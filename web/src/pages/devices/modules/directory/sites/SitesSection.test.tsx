import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeReply } from "../../../../../test/fakeApi";
import { renderWithProviders } from "../../../../../test/render";
import { SitesSection } from "./SitesSection";
import type { AdSites } from "./types";

const SITES: AdSites = {
  sites: [
    { name: "Default-First-Site-Name", description: "", location: "", topologyGenerator: "DC1", servers: [{ name: "DC1", dnsName: "dc1.corp.test", bridgehead: true }] },
    { name: "Branch", description: "", location: "", topologyGenerator: "", servers: [] },
    { name: "Depot", description: "", location: "", topologyGenerator: "", servers: [] },
  ],
  subnets: [{ name: "198.51.100.0/24", site: "Depot", location: "Yard", description: "" }],
  links: [{ name: "DEFAULTIPSITELINK", transport: "IP", sites: ["Branch", "Default-First-Site-Name"], cost: 100, intervalMinutes: 180, scheduled: false }],
  truncated: false,
};

function fake() {
  return installFakeApi({
    ...baseRoutes(sessionView({})),
    "POST /devices/:id/winmod-read/:action": (): FakeReply => ok({ action: "active_directory.sites_read", takenAt: "2026-12-26T10:00:00Z", stale: false, data: SITES, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": (req): FakeReply =>
      ok({ jobId: "j", runId: "r", action: req.params.action, status: "queued", expiresAt: "2026-12-26T11:00:00Z" }),
    "GET /winmod/runs/:id": (): FakeReply => ok({ runId: "r", status: "succeeded", ok: true, data: { done: true, before: "", after: "" }, finishedAt: "2026-12-26T10:00:00Z" }),
  } as Parameters<typeof installFakeApi>[0]);
}

const sent = (api: ReturnType<typeof fake>) => api.callsTo("POST /devices/:id/winmod/:action").map((c) => ({ action: c.params.action, body: c.body }));
const rowOf = (table: string, text: string) => within(screen.getByRole("table", { name: table })).getByText(text).closest("tr")!;

describe("Sites", () => {
  it("lists sites with their controllers and subnets, and offers delete only for an empty site", async () => {
    fake();
    renderWithProviders(<SitesSection deviceId="d1" canManage />);
    await screen.findByRole("table", { name: "Sites" });
    const first = rowOf("Sites", "Default-First-Site-Name");
    expect(within(first).getByText("Preferred bridgehead")).toBeInTheDocument();
    expect(within(first).queryByRole("button", { name: "Delete" })).toBeNull();
    expect(within(rowOf("Sites", "Depot")).getByText("198.51.100.0/24")).toBeInTheDocument();
    expect(within(rowOf("Sites", "Depot")).queryByRole("button", { name: "Delete" })).toBeNull();
    expect(within(rowOf("Sites", "Branch")).getByRole("button", { name: "Delete" })).toBeInTheDocument();
    expect(within(rowOf("Site links", "DEFAULTIPSITELINK")).getByText("180 minutes")).toBeInTheDocument();
  });

  it("offers no change without the permission", async () => {
    fake();
    renderWithProviders(<SitesSection deviceId="d1" canManage={false} />);
    await screen.findByRole("table", { name: "Sites" });
    expect(screen.queryByRole("button")).toBeNull();
  });

  it("warns that a delete is forest-wide and sends the typed confirmation", async () => {
    const api = fake();
    renderWithProviders(<SitesSection deviceId="d1" canManage />);
    await screen.findByRole("table", { name: "Sites" });
    await userEvent.click(within(rowOf("Sites", "Branch")).getByRole("button", { name: "Delete" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/whole forest/)).toBeInTheDocument();
    const go = within(dialog).getByRole("button", { name: "Delete site" });
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Type Branch to confirm/), "Branch");
    await userEvent.click(go);
    await within(dialog).findByText(/Done\./);
    expect(sent(api)).toEqual([{ action: "active_directory.site_delete", body: { params: { name: "Branch" }, confirm: "active_directory.site_delete:Branch" } }]);
  });

  it("sends only what changed of a site link, and refuses an interval that is not a step of 15", async () => {
    const api = fake();
    renderWithProviders(<SitesSection deviceId="d1" canManage />);
    await screen.findByRole("table", { name: "Sites" });
    await userEvent.click(within(rowOf("Site links", "DEFAULTIPSITELINK")).getByRole("button", { name: "Change" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText(/Type DEFAULTIPSITELINK to confirm/), "DEFAULTIPSITELINK");
    const go = within(dialog).getByRole("button", { name: "Change link" });
    expect(go).toBeDisabled();
    const every = within(dialog).getByLabelText("Replicate every (minutes)");
    await userEvent.clear(every);
    await userEvent.type(every, "20");
    expect(within(dialog).getByText(/in steps of 15/)).toBeInTheDocument();
    expect(go).toBeDisabled();
    await userEvent.clear(every);
    await userEvent.type(every, "30");
    await userEvent.click(within(dialog).getByRole("checkbox", { name: "Depot" }));
    await userEvent.click(go);
    await within(dialog).findByText(/Done\./);
    expect(sent(api)[0]!.body).toEqual({
      params: { link: "DEFAULTIPSITELINK", intervalMinutes: 30, sites: "Branch,Default-First-Site-Name,Depot" },
      confirm: "active_directory.sitelink_set:DEFAULTIPSITELINK",
    });
  });

  it("creates a site in the default link and a subnet in a chosen site", async () => {
    const api = fake();
    renderWithProviders(<SitesSection deviceId="d1" canManage />);
    await screen.findByRole("table", { name: "Sites" });
    await userEvent.click(screen.getByRole("button", { name: "Create site" }));
    let dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText("Name"), "North");
    await userEvent.type(within(dialog).getByLabelText(/Type North to confirm/), "North");
    await userEvent.click(within(dialog).getByRole("button", { name: "Create site" }));
    await within(dialog).findByText(/Done\./);
    await userEvent.click(within(dialog).getAllByRole("button", { name: "Close" }).at(-1)!);
    await userEvent.click(screen.getByRole("button", { name: "Create subnet" }));
    dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText("Subnet"), "203.0.113.0/24");
    await userEvent.selectOptions(within(dialog).getByLabelText("Site"), "Branch");
    await userEvent.type(within(dialog).getByLabelText(/Type 203.0.113.0\/24 to confirm/), "203.0.113.0/24");
    await userEvent.click(within(dialog).getByRole("button", { name: "Create subnet" }));
    await within(dialog).findByText(/Done\./);
    expect(sent(api).map((s) => (s.body as { params: unknown }).params)).toEqual([
      { name: "North", link: "DEFAULTIPSITELINK" },
      { cidr: "203.0.113.0/24", site: "Branch" },
    ]);
  });
});
