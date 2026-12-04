import { describe, expect, it } from "vitest";
import { act, cleanup, fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceAgent, DeviceScriptRun, Script } from "../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes, type FakeRequest } from "../test/fakeApi";
import { device, job, jobRun, org, script, site } from "../test/fixtures";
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

/** The run the job j9 made on a device, as the device's list of script runs gives it. */
function started(deviceId: string, deviceName: string, status: Parameters<typeof jobRun>[3], extra: Partial<DeviceScriptRun> = {}): DeviceScriptRun {
  return { ...jobRun("r9", deviceId, deviceName, status, { jobId: "j9", canViewOutput: true, stdoutBytes: 9, stderrBytes: 0, outputRemovedAt: null }), startedBy: "ana@example.com", ...extra };
}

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
    "GET /devices/:id/script-runs": ok({ items: [] }),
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
  it("runs a favourite on a device straight from the right-click menu, and shows its output in a card", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes([DISK, EVENTS, SITE_ONLY]),
      ...unreportedRoutes(),
      "GET /devices/:id/script-runs": ok({ items: [started("d1", "WEB-01", "succeeded"), { ...started("d1", "WEB-01", "failed"), id: "r1", jobId: "j1" }] }),
      "GET /job-runs/:id/output": ok({ stdout: "42% used\n", stderr: "", stdoutTruncated: false, stderrTruncated: false }),
    });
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

    // The card: what this run printed, and nothing around it.
    const card = await screen.findByRole("dialog", { name: "Disk usage on WEB-01" });
    expect(await within(card).findByText("42% used")).toBeInTheDocument();
    expect(within(card).getByText("Exit code 0")).toBeInTheDocument();
    expect(server.call("GET /job-runs/:id/output").params.id).toBe("r9");
    expect(server.call("GET /devices/:id/script-runs").params.id).toBe("d1");
    expect(within(card).queryByText("Standard error")).not.toBeInTheDocument();
    expect(within(card).queryByText(/recorded in the audit log/)).not.toBeInTheDocument();
    // One way to the run's page (the card's own), and the output can be copied or downloaded as anywhere else.
    expect(within(card).getAllByRole("link", { name: /Open the run.s page/ })).toHaveLength(1);
    expect(within(card).getByRole("link", { name: /Open the run.s page/ })).toHaveAttribute("href", "/jobs/j9/runs/r9");
    expect(within(card).getByRole("button", { name: "Download standard output" })).toBeInTheDocument();
    // No toast beside it, and the page has not changed.
    expect(screen.queryByText(/Started Disk usage/)).not.toBeInTheDocument();
    expect(location()).toBe("/devices");

    await user.click(within(card).getByRole("button", { name: "Close" }));
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
    expect(location()).toBe("/devices");
    // Focus is back on the device's row, where the menu was opened.
    expect(await row("WEB-01")).toHaveFocus();
  });

  it("shows the output live while the script runs, and what it wrote to standard error when it did", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes([DISK]),
      ...unreportedRoutes(),
      "GET /devices/:id/script-runs": ok({ items: [started("d1", "WEB-01", "running")] }),
      "GET /job-runs/:id/live-output": ok({ position: 12, tail: "working on it\n", running: true }),
    });
    renderApp("/devices");

    fireEvent.contextMenu(await row("WEB-01"));
    await user.click(screen.getByRole("menuitem", { name: "Run script" }));
    await user.click(await screen.findByRole("menuitem", { name: "Disk usage" }));
    const card = await screen.findByRole("dialog", { name: "Disk usage on WEB-01" });
    expect(await within(card).findByText("working on it")).toBeInTheDocument();
    expect(server.callsTo("GET /job-runs/:id/output")).toHaveLength(0);
    cleanup();

    installFakeApi({
      ...routes([DISK]),
      ...unreportedRoutes(),
      "GET /devices/:id/script-runs": ok({ items: [started("d1", "WEB-01", "failed", { stderrBytes: 14 })] }),
      "GET /job-runs/:id/output": ok({ stdout: "", stderr: "disk not found\n", stdoutTruncated: false, stderrTruncated: false }),
    });
    renderApp("/devices");
    fireEvent.contextMenu(await row("WEB-01"));
    await user.click(screen.getByRole("menuitem", { name: "Run script" }));
    await user.click(await screen.findByRole("menuitem", { name: "Disk usage" }));
    const failed = await screen.findByRole("dialog", { name: "Disk usage on WEB-01" });
    expect(await within(failed).findByText("disk not found")).toBeInTheDocument();
    expect(within(failed).getByText("Standard error")).toBeInTheDocument();
    expect(within(failed).getByText("Exit code 2")).toBeInTheDocument();
  });

  it("waits in the card for a run the device has not listed yet", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes([DISK]), ...unreportedRoutes() });
    renderApp("/devices");

    fireEvent.contextMenu(await row("WEB-01"));
    await user.click(screen.getByRole("menuitem", { name: "Run script" }));
    await user.click(await screen.findByRole("menuitem", { name: "Disk usage" }));
    const card = await screen.findByRole("dialog", { name: "Disk usage on WEB-01" });
    expect(await within(card).findByText("Starting…")).toBeInTheDocument();
    expect(within(card).queryByRole("link")).not.toBeInTheDocument();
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
    const card = await screen.findByRole("dialog", { name: "Event log on FRONT-DESK" });
    expect(within(card).getByText(/FRONT-DESK is offline\. The script is queued and runs when the device is back online, for up to a day\./)).toBeInTheDocument();
  });

  it("gives keyboard focus back to the tree row when the output card closes, however it was started and closed", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...routes([DISK, PWSH]),
      ...unreportedRoutes(),
      "GET /devices/:id/script-runs": ok({ items: [started("d1", "WEB-01", "succeeded")] }),
      "GET /job-runs/:id/output": ok({ stdout: "42% used\n", stderr: "", stdoutTruncated: false, stderrTruncated: false }),
    });
    renderApp("/devices");

    // Started with the keyboard, closed with Escape.
    const web = await row("WEB-01");
    act(() => web.focus());
    await user.keyboard("{Shift>}{F10}{/Shift}");
    await user.keyboard("{ArrowRight}");
    await waitFor(() => expect(screen.getByRole("menuitem", { name: "Disk usage" })).toHaveFocus());
    await user.keyboard("{Enter}");
    const card = await screen.findByRole("dialog", { name: "Disk usage on WEB-01" });
    expect(await within(card).findByText("42% used")).toBeInTheDocument();
    // The browser turns Escape into a cancel event on the dialog; jsdom does not.
    fireEvent(card, new Event("cancel", { cancelable: true }));
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
    expect(web).toHaveFocus();

    // Started through the Run dialog, closed with the Close button.
    const till = await row("TILL-01");
    act(() => till.focus());
    await user.keyboard("{Shift>}{F10}{/Shift}");
    await user.keyboard("{ArrowRight}");
    await waitFor(() => expect(screen.getByRole("menuitem", { name: "Inventory (PowerShell 7)" })).toHaveFocus());
    await user.keyboard("{Enter}");
    const dialog = await screen.findByRole("dialog", { name: "Run Inventory (PowerShell 7)" });
    await user.click(within(dialog).getByRole("button", { name: /^Run/ }));
    const second = await screen.findByRole("dialog", { name: "ran on TILL-01" });
    await user.click(within(second).getByRole("button", { name: "Close" }));
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
    expect(till).toHaveFocus();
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

    // Running from that dialog ends in the same card, not on the job's page.
    await user.click(within(dialog).getByRole("button", { name: /^Run/ }));
    await waitFor(() => expect(server.callsTo("POST /jobs")).toHaveLength(1));
    expect(await screen.findByRole("dialog", { name: "ran on TILL-01" })).toBeInTheDocument();
    expect(screen.queryByRole("dialog", { name: "Run Inventory (PowerShell 7)" })).not.toBeInTheDocument();
    expect(location()).toBe("/devices");
  });

  it("offers a starred built-in script on the devices it fits, and runs it like any other", async () => {
    const user = userEvent.setup();
    // The library has one script of this name for each platform (ADR-0094); nobody may edit either.
    const winCheck = script("b1", "Disk space check", { shell: "powershell", builtin: true, canEdit: false, category: "Disk and storage", timeoutSeconds: 120 });
    const linuxCheck = script("b2", "Disk space check", { shell: "bash", builtin: true, canEdit: false, category: "Disk and storage", timeoutSeconds: 90 });
    const server = installFakeApi({
      ...routes([winCheck, linuxCheck, EVENTS]),
      ...unreportedRoutes(),
      "GET /scripts/:id": (r: FakeRequest) => ok({ ...[winCheck, linuxCheck, EVENTS].find((s) => s.id === r.params.id), body: "true\n" }),
    });
    renderApp("/devices");

    // The Linux device is offered the Linux script only.
    fireEvent.contextMenu(await row("WEB-01"));
    await user.click(screen.getByRole("menuitem", { name: "Run script" }));
    const sub = await screen.findByRole("menu", { name: "Run script" });
    await waitFor(() => expect(within(sub).getAllByRole("menuitem").map((i) => i.textContent)).toEqual(["Disk space check"]));
    await user.click(within(sub).getByRole("menuitem", { name: "Disk space check" }));
    await waitFor(() => expect(server.callsTo("POST /jobs")).toHaveLength(1));
    expect(server.call("POST /jobs").body).toEqual({ scriptId: "b2", deviceIds: ["d1"], args: [], timeoutSeconds: 90, waitHours: 24 });
    const card = await screen.findByRole("dialog", { name: "Disk space check on WEB-01" });
    await user.click(within(card).getByRole("button", { name: "Close" }));

    // The Windows device is offered the Windows one, beside the person's own Windows favourite.
    fireEvent.contextMenu(await row("FRONT-DESK"));
    await user.click(screen.getByRole("menuitem", { name: "Run script" }));
    const winSub = await screen.findByRole("menu", { name: "Run script" });
    await waitFor(() => expect(within(winSub).getAllByRole("menuitem").map((i) => i.textContent)).toEqual(["Disk space check", "Event log"]));
    await user.click(within(winSub).getByRole("menuitem", { name: "Disk space check" }));
    await waitFor(() => expect(server.callsTo("POST /jobs")).toHaveLength(2));
    expect(server.call("POST /jobs", 1).body).toEqual({ scriptId: "b1", deviceIds: ["d2"], args: [], timeoutSeconds: 120, waitHours: 24 });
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
