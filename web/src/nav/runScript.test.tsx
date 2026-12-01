import { describe, expect, it } from "vitest";
import { act, fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceAgent, Script } from "../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes, type FakeRequest } from "../test/fakeApi";
import { device, job, org, script, site } from "../test/fixtures";
import { renderApp } from "../test/render";

const SESSION = sessionView({ permissions: ["org.view", "site.view", "device.view", "script.view", "script.run", "job.view"] });
const AGENT: DeviceAgent = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: ["job.pwsh"], powerShell7: true };

const LINUX = device("d1", "WEB-01", { platform: "linux", agent: AGENT, canRunScripts: true });
const WINDOWS_OFFLINE = device("d2", "FRONT-DESK", { agent: AGENT, canRunScripts: true, online: false, remoteOnline: false });
const NO_PWSH = device("d3", "TILL-01", { agent: { ...AGENT, powerShell7: false }, canRunScripts: true });
const READ_ONLY = device("d4", "KIOSK", { agent: AGENT, canRunScripts: false });

const DISK = script("sc1", "Disk usage", { shell: "bash" });
const EVENTS = script("sc2", "Event log", { shell: "powershell", timeoutSeconds: 60 });
const PWSH = script("sc3", "Inventory (PowerShell 7)", { shell: "pwsh" });
const SITE_ONLY = script("sc4", "Branch only", { shell: "bash", level: "site", organizationId: "o1", siteId: "other" });

function routes(favorites: Script[]) {
  return {
    ...baseRoutes(SESSION),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /devices": ok({ items: [LINUX, WINDOWS_OFFLINE, NO_PWSH, READ_ONLY] }),
    "GET /devices/:id": (r: FakeRequest) => ok([LINUX, WINDOWS_OFFLINE, NO_PWSH, READ_ONLY].find((d) => d.id === r.params.id)),
    "GET /scripts": ok({ items: favorites.map((s) => ({ ...s, favorite: true })) }),
    "GET /scripts/:id": (r: FakeRequest) => ok({ ...[DISK, EVENTS, PWSH, SITE_ONLY].find((s) => s.id === r.params.id), body: "true\n" }),
    "POST /jobs": (r: FakeRequest) => ({ status: 201, body: job("j9", "ran", { total: (r.body as { deviceIds: string[] }).deviceIds.length }) }),
    "GET /jobs/:id": ok(job("j9", "ran", { runs: [] })),
    "GET /jobs": ok({ items: [] }),
    "GET /audit": ok({ items: [] }),
    "GET /remote-access/status": ok({ address: "https://mesh.rmm.example.com", connected: true, lastSyncAt: "2026-11-01T09:59:00Z", devices: 4, devicesOnline: 3 }),
  };
}

async function row(name: string) {
  const tree = await screen.findByRole("tree");
  return within(tree).getByRole("treeitem", { name: new RegExp(`^${name},`) });
}

const location = () => screen.getByTestId("location").textContent;

describe("Run script in a device's menu", () => {
  it("runs a favourite on a device straight from the right-click menu", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes([DISK, EVENTS, SITE_ONLY]), ...unreportedRoutes() });
    renderApp("/devices");

    fireEvent.contextMenu(await row("WEB-01"));
    const menu = screen.getByRole("menu", { name: "Actions for WEB-01" });
    const runScript = within(menu).getByRole("menuitem", { name: "Run script" });
    expect(runScript).toHaveAttribute("aria-haspopup", "menu");
    await user.click(runScript);

    // Only the favourites that can run on a Linux device in this site.
    const sub = await screen.findByRole("menu", { name: "Run script" });
    await waitFor(() => expect(within(sub).getAllByRole("menuitem")).toHaveLength(1));
    expect(within(sub).getByRole("menuitem", { name: "Disk usage" })).toBeInTheDocument();
    expect(server.call("GET /scripts").query.get("favorite")).toBe("true");

    await user.click(within(sub).getByRole("menuitem", { name: "Disk usage" }));
    await waitFor(() => expect(server.callsTo("POST /jobs")).toHaveLength(1));
    expect(server.call("POST /jobs").body).toEqual({ scriptId: "sc1", deviceIds: ["d1"], args: [], timeoutSeconds: 300, waitHours: 24 });
    expect(screen.queryByRole("menu")).not.toBeInTheDocument();
    const toast = (await screen.findByText(/Started Disk usage on WEB-01\./)).closest<HTMLElement>("[role=status]")!;
    expect(toast).toHaveTextContent("Started Disk usage on WEB-01.");
    expect(within(toast).getByRole("link", { name: "View the job" })).toHaveAttribute("href", "/jobs/j9");
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  });

  it("says when the device is offline that the job is queued", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes([DISK, EVENTS]), ...unreportedRoutes() });
    renderApp("/devices");

    fireEvent.contextMenu(await row("FRONT-DESK"));
    await user.click(screen.getByRole("menuitem", { name: "Run script" }));
    await user.click(await screen.findByRole("menuitem", { name: "Event log" }));
    await waitFor(() => expect(server.callsTo("POST /jobs")).toHaveLength(1));
    expect(server.call("POST /jobs").body).toMatchObject({ scriptId: "sc2", deviceIds: ["d2"], timeoutSeconds: 60, waitHours: 24 });
    expect(await screen.findByText(/FRONT-DESK is offline\. Event log is queued and runs when it is back online, for up to a day\./)).toBeInTheDocument();
  });

  it("opens the Run dialog for that script and device where it has something to show first", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes([PWSH]), ...unreportedRoutes() });
    renderApp("/devices");

    fireEvent.contextMenu(await row("TILL-01"));
    await user.click(screen.getByRole("menuitem", { name: "Run script" }));
    await user.click(await screen.findByRole("menuitem", { name: "Inventory (PowerShell 7)" }));
    const dialog = await screen.findByRole("dialog", { name: "Run Inventory (PowerShell 7)" });
    expect(within(dialog).getByText("On TILL-01.")).toBeInTheDocument();
    expect(within(dialog).getByText(/reported no usable PowerShell 7/)).toBeInTheDocument();
    expect(server.callsTo("POST /jobs")).toHaveLength(0);
  });

  it("is not offered to someone who may not run scripts on the device", async () => {
    installFakeApi({ ...routes([DISK]), ...unreportedRoutes() });
    renderApp("/devices");

    fireEvent.contextMenu(await row("KIOSK"));
    expect(screen.queryByRole("menuitem", { name: "Run script" })).not.toBeInTheDocument();
  });

  it("says so, and links to Scripts, when there are no favourites", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes([]), ...unreportedRoutes() });
    renderApp("/devices");

    fireEvent.contextMenu(await row("WEB-01"));
    await user.click(screen.getByRole("menuitem", { name: "Run script" }));
    await user.click(await screen.findByRole("menuitem", { name: "You have no favourite scripts yet. Open Scripts to star some." }));
    await waitFor(() => expect(location()).toBe("/scripts"));
  });

  it("says when none of the favourites run on the device", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes([EVENTS]), ...unreportedRoutes() });
    renderApp("/devices");

    fireEvent.contextMenu(await row("WEB-01"));
    await user.click(screen.getByRole("menuitem", { name: "Run script" }));
    expect(await screen.findByRole("menuitem", { name: "None of your favourite scripts run on this device. Open Scripts." })).toBeInTheDocument();
  });

  it("works from the keyboard: Shift+F10, Right arrow into the submenu, Left arrow and Escape back out", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes([DISK]), ...unreportedRoutes() });
    renderApp("/devices");

    const web = await row("WEB-01");
    act(() => web.focus());
    await user.keyboard("{Shift>}{F10}{/Shift}");
    const runScript = screen.getByRole("menuitem", { name: "Run script" });
    expect(runScript).toHaveFocus();
    expect(runScript).toHaveAttribute("aria-expanded", "false");

    await user.keyboard("{ArrowRight}");
    expect(runScript).toHaveAttribute("aria-expanded", "true");
    const disk = await screen.findByRole("menuitem", { name: "Disk usage" });
    await waitFor(() => expect(disk).toHaveFocus());

    // Left arrow closes the submenu and returns to its item; Escape closes the submenu likewise; a second Escape the menu.
    await user.keyboard("{ArrowLeft}");
    expect(screen.queryByRole("menuitem", { name: "Disk usage" })).not.toBeInTheDocument();
    expect(runScript).toHaveFocus();
    await user.keyboard("{Enter}");
    await waitFor(() => expect(screen.getByRole("menuitem", { name: "Disk usage" })).toHaveFocus());
    await user.keyboard("{Escape}");
    expect(runScript).toHaveFocus();
    expect(screen.getByRole("menu", { name: "Actions for WEB-01" })).toBeInTheDocument();
    await user.keyboard("{Escape}");
    expect(screen.queryByRole("menu")).not.toBeInTheDocument();
    expect(web).toHaveFocus();

    // Enter on a script in the submenu runs it.
    await user.keyboard("{Shift>}{F10}{/Shift}");
    await user.keyboard("{ArrowRight}");
    await waitFor(() => expect(screen.getByRole("menuitem", { name: "Disk usage" })).toHaveFocus());
    await user.keyboard("{Enter}");
    await waitFor(() => expect(server.callsTo("POST /jobs")).toHaveLength(1));
  });
});
