import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { WinUtilApp, WinUtilCatalog, WinUtilDeviceState, WinUtilItem } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, job, jobRun } from "../../test/fixtures";
import { renderWithProviders } from "../../test/render";
import { DeviceWinUtil } from "./DeviceWinUtil";
import { appsByCategory, groups, itemBadge, presetSelection } from "./winutilText";

// The WinUtil tab (ADR-0107): drawn from the server's catalog, with the state each item was last read at.

const AGENT = {
  version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null,
};
const WIN = device("d1", "FRONT-DESK", { platform: "windows", agent: AGENT });

const item = (key: string, label: string, over: Partial<WinUtilItem> = {}): WinUtilItem => ({
  key, label, description: `${label} description.`, group: "Essential Tweaks", tab: "tweaks", kind: "tweak", reversible: true, checkable: true, servers: false, ...over,
});
const ITEMS: WinUtilItem[] = [
  item("WPFTweaksTelemetry", "Telemetry - Disable", { servers: true, presets: ["Standard"] }),
  item("WPFTweaksRemoveEdge", "Remove Microsoft Edge", { group: "Advanced Tweaks - CAUTION", dangerous: true, caution: true, warning: "Removes Microsoft Edge.", checkable: false }),
  item("WPFTweaksDeleteTempFiles", "Delete Temporary Files", { reversible: false, checkable: false, servers: true }),
  item("WPFToggleDarkMode", "Dark Theme for Windows", { tab: "toggles", kind: "toggle", group: "Customize Preferences", needsUser: true }),
  item("WPFMultiplaneOverlay", "Multiplane Overlay", {
    tab: "toggles", kind: "combo", group: "Customize Preferences",
    choices: [{ name: "Enabled" }, { name: "Disabled (Compatibility)", description: "OverlayTestMode=5" }, { name: "Fully Disabled" }],
  }),
  item("WPFFeatureshyperv", "Hyper-V - Enable", { tab: "features", kind: "feature", group: "Features", servers: true, needsReboot: true }),
  item("WPFFixesUpdate", "Windows Update - Reset", { tab: "fixes", kind: "fix", group: "Repair", reversible: false, checkable: false, servers: true }),
  item("appx1", "Get Help", { tab: "debloat", kind: "appx", group: "Microsoft Apps", reversible: false }),
  item("WPFchangedns", "DNS - Set to:", { tab: "dns", kind: "dns", group: "DNS", servers: true, choices: [{ name: "Default" }, { name: "Cloudflare", description: "1.1.1.1, 1.0.0.1" }] }),
];
const APPS: WinUtilApp[] = [
  { key: "7zip", name: "7-Zip", description: "An archiver.", category: "Utilities", winget: "7zip.7zip", choco: "7zip", foss: true },
  { key: "firefox", name: "Firefox", description: "A browser.", category: "Browsers", winget: "Mozilla.Firefox", foss: true },
  { key: "gh", name: "GitHub Desktop", description: "Git client.", category: "Development", choco: "git;github-desktop", foss: true },
];
const CATALOG: WinUtilCatalog = {
  catalog: "26.11.13", commit: "7".repeat(40), items: ITEMS, apps: APPS,
  omitted: [{ key: "WPFOOSUbutton", label: "O&O ShutUp10++ - Run", reason: "It downloads a third-party program." }],
  presets: { Standard: ["WPFTweaksTelemetry", "WPFTweaksGone"], Minimal: [] },
  tabs: [{ id: "tweaks", label: "Tweaks" }, { id: "toggles", label: "Toggles" }, { id: "features", label: "Features" }, { id: "fixes", label: "Fixes" }, { id: "debloat", label: "Debloat" }, { id: "dns", label: "DNS" }],
};
const STATE: WinUtilDeviceState = {
  catalog: "26.11.13", server: false, busy: false,
  items: [
    { key: "WPFTweaksTelemetry", state: "on", applied: true, lastAction: "apply", catalog: "26.11.13", updatedAt: "2026-12-10T10:00:00Z" },
    { key: "WPFToggleDarkMode", state: "mixed", applied: false, lastAction: "check", catalog: "26.11.13", updatedAt: "2026-12-10T10:00:00Z" },
    { key: "WPFTweaksRemoveEdge", state: "unknown", applied: true, lastAction: "apply", catalog: "26.11.13", updatedAt: "2026-12-10T10:00:00Z" },
    { key: "WPFFeatureshyperv", state: "failed", message: "The feature could not be enabled.", applied: false, lastAction: "apply", catalog: "26.11.13", updatedAt: "2026-12-10T10:00:00Z" },
    { key: "WPFchangedns", state: "on", choice: "Cloudflare", applied: true, lastAction: "check", catalog: "26.11.13", updatedAt: "2026-12-10T10:00:00Z" },
  ],
};

const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "winutil.run", "software.manage", "job.view"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });

function routes(session = ADMIN, state: Partial<WinUtilDeviceState> = {}) {
  return {
    ...baseRoutes(session),
    "GET /winutil/catalog": ok(CATALOG),
    "GET /devices/:id/winutil": ok({ ...STATE, ...state }),
    "GET /job-runs": ok({ items: [jobRun("r1", "d1", "FRONT-DESK", "succeeded", { jobId: "j1", scriptName: "WinUtil: apply Telemetry - Disable" })] }),
    "POST /devices/:id/winutil/runs": { status: 202, body: job("j2", "WinUtil: apply 1 item", {}) },
    "POST /devices/:id/winutil/apps": { status: 202, body: { jobs: [job("j3", "Install 7zip.7zip", {}), job("j4", "Install Mozilla.Firefox", {})] } },
  } as Parameters<typeof installFakeApi>[0];
}

describe("the catalog's reading helpers", () => {
  it("groups by heading and puts upstream's caution group last", () => {
    expect(groups(ITEMS, "tweaks").map((g) => g.name)).toEqual(["Essential Tweaks", "Advanced Tweaks - CAUTION"]);
    expect(groups(ITEMS, "dns").map((g) => g.items.length)).toEqual([1]);
  });

  it("keeps only the preset keys the catalog still has, each at its default setting", () => {
    expect(presetSelection(CATALOG, "Standard")).toEqual({ WPFTweaksTelemetry: "" });
    expect(presetSelection(CATALOG, "Nope")).toEqual({});
  });

  it("reads an item's badge from its state", () => {
    const by = (k: string) => ITEMS.find((i) => i.key === k)!;
    const row = (s: Partial<WinUtilDeviceState["items"][number]>) => ({ ...STATE.items[0]!, ...s });
    expect(itemBadge(by("WPFTweaksTelemetry"), undefined)).toBeNull();
    expect(itemBadge(by("WPFTweaksTelemetry"), row({ state: "on" }))).toMatchObject({ label: "On" });
    expect(itemBadge(by("WPFTweaksRemoveEdge"), row({ state: "unknown", applied: true }))).toMatchObject({ label: "Applied by EasyRMM" });
    expect(itemBadge(by("WPFTweaksRemoveEdge"), row({ state: "unknown", applied: false }))).toBeNull();
    expect(itemBadge(by("WPFchangedns"), row({ state: "on", choice: "Cloudflare" }))).toMatchObject({ label: "Cloudflare" });
    expect(itemBadge(by("appx1"), row({ state: "on" }))).toMatchObject({ label: "Removed" });
    expect(itemBadge(by("appx1"), row({ state: "off" }))).toMatchObject({ label: "Installed" });
    expect(itemBadge(by("WPFTweaksTelemetry"), row({ state: "failed", message: "boom" }))).toMatchObject({ label: "Failed", title: "boom" });
  });

  it("lists the applications that have a package for the manager, filtered by what is typed", () => {
    expect(appsByCategory(APPS, "", "winget").map((g) => g.name)).toEqual(["Utilities", "Browsers"]);
    expect(appsByCategory(APPS, "", "chocolatey").map((g) => g.name)).toEqual(["Utilities", "Development"]);
    expect(appsByCategory(APPS, "FIRE", "winget").flatMap((g) => g.apps.map((a) => a.key))).toEqual(["firefox"]);
  });
});

describe("the WinUtil tab", () => {
  it("shows each item with the state it was last read at, and what it needs", async () => {
    installFakeApi(routes());
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    expect(await screen.findByText("Telemetry - Disable")).toBeInTheDocument();
    expect(screen.getByText("26.11.13")).toBeInTheDocument();
    const row = screen.getByText("Telemetry - Disable").closest("li")!;
    expect(within(row).getByText("On")).toBeInTheDocument();
    const edge = screen.getByText("Remove Microsoft Edge").closest("li")!;
    expect(within(edge).getByText("Applied by EasyRMM")).toBeInTheDocument();
    expect(within(edge).getByText("Can break something")).toBeInTheDocument();
    expect(within(edge).getByText("Removes Microsoft Edge.")).toBeInTheDocument();
    const del = screen.getByText("Delete Temporary Files").closest("li")!;
    expect(within(del).getByText("Cannot be undone")).toBeInTheDocument();
    const user = userEvent.setup();
    await user.click(screen.getByRole("tab", { name: "Toggles" }));
    const dark = (await screen.findByText("Dark Theme for Windows")).closest("li")!;
    expect(within(dark).getByText("Partly")).toBeInTheDocument();
    expect(within(dark).getByText("Every user")).toBeInTheDocument();
    await user.click(screen.getByRole("tab", { name: "Features" }));
    const hv = (await screen.findByText("Hyper-V - Enable")).closest("li")!;
    expect(within(hv).getByText("Failed")).toBeInTheDocument();
    expect(within(hv).getByText("The feature could not be enabled.")).toBeInTheDocument();
    expect(within(hv).getByText("Restart needed")).toBeInTheDocument();
    await user.click(screen.getByRole("tab", { name: "DNS" }));
    expect(await screen.findByText("Cloudflare", { selector: "span" })).toBeInTheDocument();
    expect(screen.getByText(/Left out of WinUtil's list \(1\)/)).toBeInTheDocument();
    expect(screen.getByText("Recent runs")).toBeInTheDocument();
  });

  it("applies the chosen items after the person has read and agreed, and asks the server with keys only", async () => {
    const server = installFakeApi(routes());
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole("checkbox", { name: "Choose Telemetry - Disable" }));
    await user.click(screen.getByRole("checkbox", { name: /restore point/ }));
    await user.click(screen.getByRole("button", { name: "Apply" }));
    const dialog = await screen.findByRole("dialog", { name: "Apply 1 item on FRONT-DESK" });
    const confirm = within(dialog).getByRole("button", { name: "Apply" });
    expect(confirm).toBeDisabled();
    expect(within(dialog).getByText("A restore point is made first. If it cannot be made, nothing is changed.")).toBeInTheDocument();
    await user.click(within(dialog).getByRole("checkbox", { name: /I have read/ }));
    await user.click(confirm);
    await waitFor(() => expect(server.callsTo("POST /devices/:id/winutil/runs")).toHaveLength(1));
    expect(server.call("POST /devices/:id/winutil/runs").body).toEqual({
      action: "apply", items: [{ key: "WPFTweaksTelemetry" }], restorePoint: true, confirm: { agreed: true },
    });
    // The choice is cleared once the job is made.
    await waitFor(() => expect(screen.queryByRole("region", { name: "Chosen items" })).not.toBeInTheDocument());
  });

  it("asks for the computer's name before an item that can break something", async () => {
    const server = installFakeApi(routes());
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole("checkbox", { name: "Choose Remove Microsoft Edge" }));
    await user.click(screen.getByRole("button", { name: "Apply" }));
    const dialog = await screen.findByRole("dialog");
    await user.click(within(dialog).getByRole("checkbox", { name: /I have read/ }));
    const button = within(dialog).getByRole("button", { name: "Apply" });
    expect(button).toBeDisabled();
    expect(within(dialog).getByText(/Removes Microsoft Edge\./)).toBeInTheDocument();
    await user.type(within(dialog).getByLabelText(/Type the computer's name/), "front-desk");
    await user.click(button);
    await waitFor(() => expect(server.callsTo("POST /devices/:id/winutil/runs")).toHaveLength(1));
    expect(server.call("POST /devices/:id/winutil/runs").body).toMatchObject({ confirm: { agreed: true, typed: "front-desk" } });
  });

  it("offers undo only when every chosen item can be undone, and check only for items that can be read", async () => {
    const server = installFakeApi(routes());
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole("checkbox", { name: "Choose Delete Temporary Files" }));
    expect(screen.getByRole("button", { name: "Undo" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Check" })).toBeDisabled();
    await user.click(screen.getByRole("checkbox", { name: "Choose Delete Temporary Files" }));
    await user.click(screen.getByRole("checkbox", { name: "Choose Telemetry - Disable" }));
    expect(screen.getByRole("button", { name: "Undo" })).toBeEnabled();
    await user.click(screen.getByRole("button", { name: "Check" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/winutil/runs")).toHaveLength(1));
    // A check needs no agreement.
    expect(server.call("POST /devices/:id/winutil/runs").body).toEqual({ action: "check", items: [{ key: "WPFTweaksTelemetry" }], restorePoint: false, confirm: { agreed: false } });
  });

  it("checks every readable item of the tab, and applies a preset's items", async () => {
    const server = installFakeApi(routes());
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole("button", { name: "Check this tab" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/winutil/runs")).toHaveLength(1));
    expect((server.call("POST /devices/:id/winutil/runs").body as { items: { key: string }[] }).items.map((i) => i.key)).toEqual(["WPFTweaksTelemetry"]);
    await user.selectOptions(screen.getByLabelText("Choose a preset"), "Standard");
    expect(screen.getByRole("checkbox", { name: "Choose Telemetry - Disable" })).toBeChecked();
    expect(screen.getByText("1 chosen")).toBeInTheDocument();
  });

  it("sends the chosen setting of a combo item", async () => {
    const server = installFakeApi(routes());
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole("tab", { name: "DNS" }));
    await user.selectOptions(await screen.findByLabelText("Setting of DNS - Set to:"), "Cloudflare");
    expect(screen.getByRole("checkbox", { name: "Choose DNS - Set to:" })).toBeChecked();
    await user.click(screen.getByRole("button", { name: "Apply" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText("DNS - Set to:: Cloudflare")).toBeInTheDocument();
    await user.click(within(dialog).getByRole("checkbox", { name: /I have read/ }));
    await user.click(within(dialog).getByRole("button", { name: "Apply" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/winutil/runs")).toHaveLength(1));
    expect(server.call("POST /devices/:id/winutil/runs").body).toMatchObject({ items: [{ key: "WPFchangedns", choice: "Cloudflare" }] });
  });

  it("shows the server's refusal inside the dialog", async () => {
    const server = installFakeApi(routes());
    server.on("POST /devices/:id/winutil/runs", fail(409, "winutil_busy", "Another WinUtil run is open on FRONT-DESK."));
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole("checkbox", { name: "Choose Telemetry - Disable" }));
    await user.click(screen.getByRole("button", { name: "Undo" }));
    const dialog = await screen.findByRole("dialog", { name: "Undo 1 item on FRONT-DESK" });
    await user.click(within(dialog).getByRole("checkbox", { name: /I have read/ }));
    await user.click(within(dialog).getByRole("button", { name: "Undo" }));
    expect(await within(dialog).findByText("Another WinUtil run is open on FRONT-DESK.")).toBeInTheDocument();
  });

  it("is read only to someone without winutil.run", async () => {
    installFakeApi(routes(VIEWER));
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    const box = await screen.findByRole("checkbox", { name: "Choose Telemetry - Disable" });
    expect(box).toBeDisabled();
    expect(screen.queryByRole("button", { name: "Check this tab" })).not.toBeInTheDocument();
    expect(screen.getByText(/needs the winutil.run permission/)).toBeInTheDocument();
    expect(screen.getByText("On")).toBeInTheDocument();
  });

  it("shows a server only what is for a server, and says so", async () => {
    installFakeApi(routes(ADMIN, { server: true }));
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    expect(await screen.findByText("This is a Windows Server")).toBeInTheDocument();
    expect(screen.getByRole("checkbox", { name: "Choose Telemetry - Disable" })).toBeEnabled();
    expect(screen.getByRole("checkbox", { name: "Choose Remove Microsoft Edge" })).toBeDisabled();
    expect(screen.getAllByText("Not offered on a server.").length).toBeGreaterThan(0);
  });

  it("holds the buttons while a run is open", async () => {
    installFakeApi(routes(ADMIN, { busy: true }));
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    expect(await screen.findByText(/A WinUtil run is open on this computer/)).toBeInTheDocument();
    const user = userEvent.setup();
    await user.click(screen.getByRole("checkbox", { name: "Choose Telemetry - Disable" }));
    expect(screen.getByRole("button", { name: "Apply" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Check this tab" })).toBeDisabled();
  });
});

describe("applications", () => {
  it("installs the chosen ones through the package jobs, with the manager's packages", async () => {
    const server = installFakeApi(routes());
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole("tab", { name: "Applications" }));
    expect(screen.queryByText("GitHub Desktop")).not.toBeInTheDocument(); // no winget package
    await user.click(screen.getByRole("checkbox", { name: "Choose 7-Zip" }));
    await user.click(screen.getByRole("checkbox", { name: "Choose Firefox" }));
    await user.click(screen.getByRole("button", { name: "Install 2 selected" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/winutil/apps")).toHaveLength(1));
    expect(server.call("POST /devices/:id/winutil/apps").body).toEqual({ manager: "winget", apps: ["7zip", "firefox"] });
    expect(await screen.findByText(/Started 2 installs/)).toBeInTheDocument();
  });

  it("switches the manager, filters by name, and drops a choice the other manager cannot install", async () => {
    const server = installFakeApi(routes());
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole("tab", { name: "Applications" }));
    await user.click(screen.getByRole("checkbox", { name: "Choose Firefox" }));
    await user.selectOptions(screen.getByLabelText("Package manager"), "chocolatey");
    expect(screen.queryByText("Firefox")).not.toBeInTheDocument();
    expect(screen.getByText("GitHub Desktop")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /Install\s+selected/ })).toBeDisabled();
    await user.type(screen.getByLabelText("Find an application"), "7-zip");
    expect(screen.queryByText("GitHub Desktop")).not.toBeInTheDocument();
    await user.click(screen.getByRole("checkbox", { name: "Choose 7-Zip" }));
    await user.click(screen.getByRole("button", { name: "Install 1 selected" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/winutil/apps")).toHaveLength(1));
    expect(server.call("POST /devices/:id/winutil/apps").body).toEqual({ manager: "chocolatey", apps: ["7zip"] });
  });

  it("cannot install without software.manage", async () => {
    installFakeApi(routes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "winutil.run"] })));
    renderWithProviders(<DeviceWinUtil device={WIN} />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole("tab", { name: "Applications" }));
    expect(screen.getByRole("checkbox", { name: "Choose 7-Zip" })).toBeDisabled();
    expect(screen.queryByRole("button", { name: /Install/ })).not.toBeInTheDocument();
    expect(screen.getByText(/needs the software.manage permission/)).toBeInTheDocument();
  });
});
