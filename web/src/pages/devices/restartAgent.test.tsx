import { afterEach, describe, expect, it } from "vitest";
import { cleanup, fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device, org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// Restarting a device's agent (tier 2): a button on the device page and an item in the tree's menu, the name typed,
// and the server's reason shown when it says no.

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const SESSION = sessionView({
  isSuperAdmin: false,
  permissions: ["org.view", "site.view", "device.view", "device.edit", "job.view"],
});
const START = "POST /devices/:id/agent-restart";

function routes(d: ReturnType<typeof device>, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(SESSION),
    ...unreportedRoutes(),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /devices": ok({ items: [d] }),
    "GET /devices/:id": ok(d),
    "GET /devices/:id/repairs": ok({ items: [] }),
    "GET /job-runs": ok({ items: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("Restart agent", () => {
  afterEach(cleanup);

  it("asks for the name, then restarts, from the device page", async () => {
    const user = userEvent.setup();
    const d = device("d1", "SRV-01", { platform: "linux", online: true, agent: AGENT, canRestartAgent: true });
    const server = installFakeApi(routes(d, { [START]: () => ({ status: 202, body: { id: "j1", kind: "agent_restart" } }) }));
    renderApp("/devices/d1");
    await user.click(await screen.findByRole("button", { name: "Restart agent…" }));
    const ask = await screen.findByRole("dialog", { name: "Restart the agent on SRV-01?" });
    const go = within(ask).getByRole("button", { name: "Restart agent" });
    expect(go).toBeDisabled();
    expect(within(ask).getByText(/audit log/)).toBeInTheDocument();
    await user.type(within(ask).getByRole("textbox"), "SRV-01");
    await user.click(go);
    await waitFor(() => expect(server.callsTo(START)).toHaveLength(1));
    expect(server.callsTo(START)[0]!.body).toEqual({ confirm: "SRV-01" });
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "Restart the agent on SRV-01?" })).not.toBeInTheDocument());
  });

  it("shows why the server refused", async () => {
    const user = userEvent.setup();
    const d = device("d1", "SRV-01", { platform: "windows", online: true, agent: AGENT, canRestartAgent: true });
    installFakeApi(routes(d, { [START]: fail(409, "agent_updating", "The agent is updating. Restart it when the update has finished.") }));
    renderApp("/devices/d1");
    await user.click(await screen.findByRole("button", { name: "Restart agent…" }));
    const ask = await screen.findByRole("dialog");
    await user.type(within(ask).getByRole("textbox"), "SRV-01");
    await user.click(within(ask).getByRole("button", { name: "Restart agent" }));
    expect(await within(ask).findByText(/The agent is updating/)).toBeInTheDocument();
  });

  it("is not offered to someone who may not", async () => {
    const d = device("d1", "SRV-01", { platform: "linux", online: true, agent: AGENT, canRestartAgent: false });
    installFakeApi(routes(d));
    renderApp("/devices/d1");
    await screen.findByRole("heading", { name: "SRV-01" });
    expect(screen.queryByRole("button", { name: "Restart agent…" })).not.toBeInTheDocument();
  });

  it("is in the tree's menu, and opens the same dialog without leaving the page", async () => {
    const user = userEvent.setup();
    const d = device("d1", "SRV-01", { platform: "linux", online: true, agent: AGENT, canRestartAgent: true });
    installFakeApi(routes(d, { "GET /scripts": ok({ items: [] }), "GET /alerts/devices": ok({ items: [] }), "GET /jobs": ok({ items: [] }) }));
    renderApp("/devices");
    const tree = await screen.findByRole("tree", { name: "Devices: organizations, sites, groups and devices" });
    const row = await within(tree).findByRole("treeitem", { name: /^SRV-01/ });
    fireEvent.contextMenu(row);
    await user.click(within(screen.getByRole("menu", { name: "Actions for SRV-01" })).getByRole("menuitem", { name: "Restart agent…" }));
    expect(await screen.findByRole("dialog", { name: "Restart the agent on SRV-01?" })).toBeInTheDocument();
    expect(screen.getByTestId("location").textContent).toBe("/devices");
  });
});
