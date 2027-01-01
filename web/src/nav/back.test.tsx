import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes, type FakeRequest } from "../test/fakeApi";
import { device, org, script, site } from "../test/fixtures";
import { browserBack, renderApp } from "../test/render";

// Back, the browser's and the sidebar's, one flow or more for each section (docs/notes/navigation-back.md). The URL
// is all that says what is shown, so each step checks the page as well as the address.

const ADMIN = sessionView({
  permissions: ["org.view", "site.view", "device.view", "alert.view", "log.view", "patch.view", "script.view", "script.manage", "script.run", "job.view", "quickassist.view", "user.view", "audit.view", "settings.manage", "doc.view"],
});

const DB01 = device("d1", "DB-01");
const routes = {
  // Each page asks for more than these tests are about: an empty list answers it. Routes named below take precedence.
  "GET /:a/:b": ok({ items: [] }),
  "GET /:a/:b/:c": ok({ items: [] }),
  ...unreportedRoutes(),
  ...baseRoutes(ADMIN),
  "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
  "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
  "GET /devices": ok({ items: [DB01] }),
  "GET /devices/:id": (_: FakeRequest) => ok(DB01),
  "GET /scripts": ok({ items: [script("sc1", "Disk usage")] }),
  "GET /scripts/:id": ok(script("sc1", "Disk usage", { body: "Get-Volume", canEdit: true })),
  "GET /devices/:id/script-runs": ok({ items: [] }),
  "GET /jobs": ok({ items: [] }),
  "GET /audit": ok({ items: [] }),
  "GET /users": ok({ items: [] }),
  "GET /patching": ok({ configured: false }),
  "GET /organizations/:id/quickassist/sessions": ok({ items: [] }),
  "GET /quickassist/requests": ok({ sessions: [] }),
  "GET /logs/overview": ok({ sources: [], apps: [] }),
  "GET /logs/searches": ok({ items: [] }),
};

const location = () => screen.getByTestId("location").textContent;
const at = (url: string) => waitFor(() => expect(location()).toBe(url));
const sidebar = () => screen.getByRole("navigation", { name: "Main" });
const warehouseRow = async () => within(await screen.findByRole("tree")).findByRole("treeitem", { name: /^Head office/ });
const deviceRow = async () => {
  const tree = await screen.findByRole("tree");
  return within(tree).findByRole("treeitem", { name: /^DB-01/ });
};

function start(path: string) {
  installFakeApi(routes);
  return renderApp(path);
}

describe("Back", () => {
  it("returns from a device's scripts to the library, page and navigation together", async () => {
    const user = userEvent.setup();
    start("/scripts");
    expect(await screen.findByRole("columnheader", { name: "Name" })).toBeInTheDocument();
    await user.click(await deviceRow());
    await at("/scripts?library=o1&deviceId=d1");
    expect(await screen.findByRole("heading", { name: "Runs on this device" })).toBeInTheDocument();

    browserBack();
    await at("/scripts");
    expect(screen.queryByRole("heading", { name: "Runs on this device" })).not.toBeInTheDocument();
    expect(await screen.findByRole("columnheader", { name: "Name" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /^All scripts/ })).toHaveAttribute("aria-current", "page");
  });

  it("in the sidebar goes up one level and takes the page along", async () => {
    const user = userEvent.setup();
    start("/scripts?library=o1&deviceId=d1");
    await screen.findByRole("heading", { name: "Runs on this device" });
    await user.click(within(sidebar()).getByRole("button", { name: "Back to all scripts" }));
    await at("/scripts");
    expect(screen.queryByRole("heading", { name: "Runs on this device" })).not.toBeInTheDocument();
    await user.click(await within(sidebar()).findByRole("button", { name: "Back to the main menu" }));
    await at("/");
    expect(within(sidebar()).getByRole("link", { name: "Scripts" })).toHaveFocus();
    // The browser's Back brings the section's navigation back with its page.
    browserBack();
    await at("/scripts");
    expect(await screen.findByRole("tree")).toBeInTheDocument();
  });

  it("from a script saved in the edit form skips the form", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes, "PATCH /scripts/:id": ok(script("sc1", "Disk usage")) });
    renderApp("/scripts");
    await user.click(await screen.findByRole("link", { name: "Disk usage" }));
    await user.click(await screen.findByRole("link", { name: "Edit" }));
    await at("/scripts/sc1/edit");
    await user.click(await screen.findByRole("button", { name: "Save changes" }));
    await at("/scripts/sc1");
    browserBack();
    await at("/scripts");
  });

  it("returns from a narrowed job list and from an organization's scope in Devices, alerts and logs", async () => {
    const user = userEvent.setup();
    for (const [path, scoped] of [
      ["/jobs", "/jobs?organizationId=o1&siteId=s1"],
      ["/devices", "/devices?organizationId=o1&siteId=s1"],
      ["/alerts", "/alerts?organizationId=o1&siteId=s1"],
      ["/logs?view=search", "/logs?view=search&organizationId=o1&siteId=s1"],
      ["/patching", "/patching?organizationId=o1&siteId=s1"],
    ] as const) {
      const view = start(path);
      await user.click(await warehouseRow());
      await at(scoped);
      expect(await warehouseRow()).toHaveAttribute("aria-selected", "true");
      browserBack();
      await at(path);
      expect(await warehouseRow()).toHaveAttribute("aria-selected", "false");
      view.unmount();
    }
  });

  it("returns from each settings part to the one before", async () => {
    const user = userEvent.setup();
    start("/settings");
    await user.click(await within(await screen.findByRole("navigation", { name: "Main" })).findByRole("link", { name: "Audit log" }));
    await at("/settings?tab=audit");
    browserBack();
    await at("/settings");
    expect(await screen.findByRole("heading", { name: "Users", level: 1 })).toBeInTheDocument();
  });

  it("returns from a Quick Assist view", async () => {
    const user = userEvent.setup();
    start("/quickassist");
    await user.click(await within(await screen.findByRole("navigation", { name: "Main" })).findByRole("link", { name: "Ended" }));
    await at("/quickassist?view=ended");
    browserBack();
    await at("/quickassist");
  });

  it("returns from an organization's section and its documentation page, one step each", async () => {
    const user = userEvent.setup();
    const page = { id: "p1", title: "Backup routine", section: "", body: "Nightly.", format: "markdown", version: 1, updatedAt: "2026-11-01T10:00:00Z", organizationId: "o1", canManage: false };
    installFakeApi({ ...routes, "GET /organizations/:id": ok(org("o1", "Northwind Traders")), "GET /pages": ok({ items: [page] }), "GET /pages/:id": ok(page), "GET /pages/:id/links": ok({ assets: [] }), "GET /attachments": ok({ items: [] }) });
    renderApp("/organizations/o1");
    await user.click(await screen.findByRole("tab", { name: "Documentation" }));
    await at("/organizations/o1?tab=documentation");
    await user.click(await screen.findByRole("button", { name: "Backup routine" }));
    await at("/organizations/o1?tab=documentation&page=p1");
    expect(await screen.findByText("Nightly.")).toBeInTheDocument();
    browserBack();
    await at("/organizations/o1?tab=documentation");
    expect(await screen.findByRole("button", { name: "Backup routine" })).toBeInTheDocument();
    browserBack();
    await at("/organizations/o1");
    expect(screen.getByRole("tab", { name: "Overview" })).toHaveAttribute("aria-selected", "true");
  });

  it("does not step through what was typed in a search box", async () => {
    const user = userEvent.setup();
    start("/devices");
    await user.click(await warehouseRow());
    await user.type(await screen.findByLabelText("Search"), "db");
    await at("/devices?organizationId=o1&siteId=s1&q=db");
    browserBack();
    await at("/devices");
  });
});
