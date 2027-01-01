// ADR-0143 slice L3: the work sections follow the Organizations tree, narrow in place, and say what they show.
import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../test/fakeApi";
import { device, org, site } from "../test/fixtures";
import { renderApp } from "../test/render";

const SESSION = sessionView({
  permissions: ["org.view", "site.view", "device.view", "script.view", "script.run", "automation.view", "automation.manage", "software.manage", "log.view", "quickassist.view", "quickassist.link.create"],
});
const ORGS = [org("o1", "Northwind Traders"), org("o2", "Contoso Dental Group")];
const SITES = [site("s1", "o1", "Head office"), site("s3", "o2", "Main clinic", { organizationName: "Contoso Dental Group" })];
const DB01 = device("d1", "DB-01", { deviceGroupId: "g1" });
const GROUP = { id: "g1", siteId: "s1", organizationId: "o1", name: "Servers" };

const schedule = (id: string, name: string, targets: object) => ({
  id,
  organizationId: "o1",
  organizationName: "Northwind Traders",
  siteId: "s1",
  siteName: "Head office",
  name,
  schedule: { kind: "daily", at: "03:00" },
  stepKind: "restart",
  step: {},
  scriptId: null,
  scriptName: "",
  scriptArgs: [],
  targets,
  timezone: "UTC",
  state: "active",
  nextRunAt: null,
  ownerEmail: "alex@example.com",
  canEdit: false,
});

const deployment = (id: string, name: string, scope: string, siteId: string | null, groupId: string | null) => ({
  id,
  organizationId: "o1",
  name,
  scope,
  siteId,
  siteName: siteId ? "Head office" : "",
  groupId,
  groupName: groupId ? "Servers" : "",
  config: { products: [], channel: "current", activation: { mode: "user" } },
  source: "microsoft",
  autoInstall: false,
  enabled: true,
  lastInstalledAt: null,
  lastInstalledDevices: null,
});

function fake() {
  return installFakeApi({
    ...baseRoutes(SESSION),
    "GET /organizations": ok({ items: ORGS }),
    "GET /sites": ok({ items: SITES }),
    "GET /sites/:id/device-groups": ok({ items: [GROUP] }),
    "GET /device-tree": ok({ groups: [GROUP], counts: [{ siteId: "s1", groupId: "g1", total: 1, online: 1 }] }),
    "GET /devices": ok({ items: [DB01] }),
    "GET /devices/:id": ok(DB01),
    "GET /scheduled-tasks": ok({ items: [schedule("t1", "Whole site", { deviceIds: [] }), schedule("t2", "Servers nightly", { deviceIds: [], selection: { kind: "group", id: "g1" } })] }),
    "GET /scheduled-tasks/calendar": ok({ entries: [], windows: [] }),
    "GET /automations": ok({ items: [] }),
    "GET /software/catalog": ok({ items: [] }),
    "GET /software/office/options": ok({ products: [], channels: [] }),
    "GET /software/office/deployments": ok({
      items: [
        deployment("x1", "Everyone", "org", null, null),
        deployment("x2", "Head office Office", "site", "s1", null),
        deployment("x3", "Other site", "site", "s9", null),
        deployment("x4", "Server group Office", "group", "s1", "g1"),
      ],
    }),
    "GET /quickassist/waiting": ok({ waiting: 0 }),
    "GET /quickassist/settings": ok({ mode: "own_test" }),
    "GET /quickassist/requests": ok({ sessions: [] }),
    "GET /organizations/:id/quickassist/sessions": (r: FakeRequest) =>
      ok({
        sessions:
          r.params.id === "o2"
            ? [{ id: "q1", deviceName: "RECEPTION", linkName: "Call", state: "requested", requestedAt: "2026-11-01T09:00:00Z", expiresAt: "2030-01-01T00:00:00Z", elevated: true }]
            : [],
      }),
    "GET /logs/overview": ok({ since: "2026-11-01T00:00:00Z", until: "2026-11-02T00:00:00Z", bucket: "hour", total: 0, series: [], sources: [], apps: [], devices: [] }),
  });
}

const note = () => screen.findByTestId("scope-note");
const location = () => screen.getByTestId("location").textContent;
const asked = (api: ReturnType<typeof fake>, path: string) => api.calls.filter((c) => c.path === path).at(-1);

describe("work sections follow the tree", () => {
  it("narrows Scheduled to a site in place, and says what a group shows with the group's tasks first", async () => {
    const api = fake();
    const user = userEvent.setup();
    renderApp("/scheduled");
    const tree = await screen.findByRole("tree", { name: "Scheduled: organizations, sites, groups and devices" });
    expect(screen.queryByTestId("scope-note")).not.toBeInTheDocument();
    await user.click(await within(tree).findByRole("treeitem", { name: "Head office" }));
    await waitFor(() => expect(location()).toBe("/scheduled?organizationId=o1&siteId=s1"));
    expect((await note()).textContent).toContain("Tasks set up for the site Head office.");
    await waitFor(() => expect(asked(api, "/scheduled-tasks")?.query.get("siteId")).toBe("s1"));

    await user.click(within(tree).getByRole("treeitem", { name: "Servers" }));
    await waitFor(() => expect(screen.getByTestId("scope-note").textContent).toContain("those that name the group Servers first"));
    const rows = await screen.findAllByRole("row");
    expect(rows[1]!.textContent).toContain("Servers nightly");
    expect(rows[1]!.textContent).toContain("Names this group");
    expect(asked(api, "/scheduled-tasks")?.query.get("siteId")).toBe("s1");
  });

  it("lists every organization's workflows until a node is chosen, then its organization's", async () => {
    const api = fake();
    renderApp("/automations");
    await screen.findByText("No workflows yet");
    expect(screen.queryByTestId("scope-note")).not.toBeInTheDocument();
    expect(asked(api, "/automations")?.query.get("organizationId")).toBeNull();
  });

  it("says a site's workflows are its organization's", async () => {
    const api = fake();
    renderApp("/automations?organizationId=o1&siteId=s1");
    await waitFor(() => expect(screen.getByTestId("scope-note").textContent).toBe("Workflows belong to an organization: these are all of Northwind Traders's, not only those that reach the site Head office."));
    expect(asked(api, "/automations")?.query.get("organizationId")).toBe("o1");
  });

  it("narrows Office deployments to those that cover the site or group, and picks no organization itself", async () => {
    const api = fake();
    renderApp("/software?tab=office");
    await screen.findByText("Other site");
    expect(screen.getByRole("button", { name: "New deployment" })).toBeDisabled();
    expect(asked(api, "/software/office/deployments")?.query.get("organizationId")).toBeNull();
  });

  it("shows a group its own, its site's and the organization's deployments", async () => {
    fake();
    renderApp("/software?tab=office&organizationId=o1&siteId=s1&groupId=g1");
    await screen.findByText("Server group Office");
    expect(screen.getByText("Everyone")).toBeInTheDocument();
    expect(screen.getByText("Head office Office")).toBeInTheDocument();
    expect(screen.queryByText("Other site")).not.toBeInTheDocument();
    expect(screen.getAllByTestId("scope-note").map((n) => n.textContent)).toContain("Office packages belong to an organization: these are all of Northwind Traders's packages.");
  });

  it("shows Quick Assist of all organizations, and one only when chosen", async () => {
    const api = fake();
    const user = userEvent.setup();
    renderApp("/quickassist");
    expect(await screen.findByText("RECEPTION")).toBeInTheDocument();
    const select = screen.getByLabelText("Organization");
    expect(select).toHaveValue("");
    expect(screen.getByRole("cell", { name: "Contoso Dental Group" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "New link" })).toBeDisabled();
    expect(api.calls.some((c) => c.path === "/organizations/o1/quickassist/sessions")).toBe(true);
    await user.selectOptions(select, "o1");
    await screen.findByText("No requests waiting");
    expect(screen.getByRole("button", { name: "New link" })).toBeEnabled();
    expect(screen.queryByTestId("scope-note")).not.toBeInTheDocument();
    expect(within(screen.getByRole("navigation", { name: "Main" })).getByRole("link", { name: "Ended" })).toHaveAttribute("href", "/quickassist?view=ended&organizationId=o1");
  });

  it("asks the logs of a chosen group by its computers", async () => {
    const api = fake();
    renderApp("/logs?organizationId=o1&siteId=s1&groupId=g1");
    await waitFor(() => expect(screen.getByTestId("scope-note").textContent).toBe("Logs of the group Servers: 1 computer."));
    await waitFor(() => expect(api.calls.some((c) => c.path === "/logs/overview" && c.query.get("devices") === "d1")).toBe(true));
    // Nothing but the filters' own list of sources was asked without the group.
    expect(api.calls.filter((c) => c.path === "/logs/overview" && !c.query.get("facets")).every((c) => c.query.get("devices") === "d1")).toBe(true);
  });
});
