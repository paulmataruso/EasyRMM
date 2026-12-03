import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Script } from "../../api/types";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView, type FakeRequest } from "../../test/fakeApi";
import { device, job, org, script, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const location = () => screen.getByTestId("location").textContent;

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };

const SCRIPTS: Script[] = [
  script("sc1", "Disk usage", { description: "Shows free space on every mount.", body: "df -h\n" }),
  script("sc2", "Restart print spooler", {
    level: "site",
    organizationId: "o1",
    organizationName: "Northwind Traders",
    siteId: "s1",
    siteName: "Head office",
    shell: "sh",
    timeoutSeconds: 60,
  }),
];

const ADMIN = sessionView({
  permissions: ["org.view", "site.view", "site.manage", "device.view", "script.view", "script.manage", "script.run", "job.view", "job.manage"],
});
const TECHNICIAN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "script.view", "script.run", "job.view", "job.manage"] });

const lists = {
  "GET /organizations": ok({ items: [org("o1", "Northwind Traders"), org("o2", "Contoso Dental Group", { canManage: false })] }),
  "GET /sites": (r: FakeRequest) =>
    ok({
      items: [site("s1", "o1", "Head office"), site("s2", "o1", "Warehouse", { canManage: false })].filter((s) => s.organizationId === r.query.get("organizationId")),
    }),
};

function scriptList(r: FakeRequest) {
  const q = (r.query.get("q") ?? "").toLowerCase();
  return ok({
    items: SCRIPTS.filter(
      (s) =>
        (!q || s.name.toLowerCase().includes(q)) &&
        (r.query.get("level") !== "shared" || s.level === "shared") &&
        (!r.query.get("organizationId") || s.organizationId === r.query.get("organizationId")),
    ).map(({ body: _body, ...rest }) => rest),
  });
}

describe("scripts", () => {
  it("lists the library and filters it on the server", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...baseRoutes(ADMIN), ...lists, "GET /scripts": scriptList });
    renderApp("/scripts");

    const table = await screen.findByRole("table");
    expect(within(table).getByRole("link", { name: "Disk usage" })).toBeInTheDocument();
    expect(within(table).getByText("Shows free space on every mount.")).toBeInTheDocument();
    expect(within(table).getAllByText("Northwind Traders / Head office").length).toBeGreaterThan(0);
    expect(within(table).getByText("1 minute")).toBeInTheDocument();
    expect(within(screen.getByRole("main")).getByText("2 scripts")).toBeInTheDocument();
    expect(within(screen.getByRole("main")).getByRole("link", { name: "New script" })).toHaveAttribute("href", "/scripts/new");

    await user.selectOptions(screen.getByLabelText("Library"), "Shared library");
    await waitFor(() => expect(within(screen.getByRole("table")).queryByText("Restart print spooler")).not.toBeInTheDocument());
    expect(server.callsTo("GET /scripts").at(-1)?.query.get("level")).toBe("shared");
    expect(location()).toBe("/scripts?library=shared");

    await user.selectOptions(screen.getByLabelText("Library"), "Northwind Traders");
    await waitFor(() => expect(server.callsTo("GET /scripts").at(-1)?.query.get("organizationId")).toBe("o1"));

    await user.type(screen.getByLabelText("Search"), "zzz");
    expect(await screen.findByText("No scripts match these filters")).toBeInTheDocument();
  });

  it("tells people who cannot write scripts who adds them", async () => {
    installFakeApi({ ...baseRoutes(TECHNICIAN), ...lists, "GET /scripts": ok({ items: [] }) });
    renderApp("/scripts");
    expect(await screen.findByText("No scripts yet")).toBeInTheDocument();
    expect(screen.getByText(/An administrator adds scripts to the library/)).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "New script" })).not.toBeInTheDocument();
    // The sidebar offers scripts and jobs to roles that see them.
    await userEvent.click(screen.getByRole("button", { name: "Back to the main menu" }));
    const nav = screen.getByRole("navigation", { name: "Main" });
    expect(within(nav).getByRole("link", { name: "Scripts" })).toBeInTheDocument();
    expect(within(nav).getByRole("link", { name: "Jobs" })).toBeInTheDocument();
  });

  it("adds a site script, checking what is missing first", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      ...lists,
      "POST /scripts": (r) => ({ status: 201, body: script("new1", (r.body as Script).name, { ...(r.body as Script), level: "site" }) }),
      "GET /scripts/:id": (r) => ok(script(r.params.id ?? "", "Clear temp", { body: "rm -rf /tmp/app-cache\n" })),
      "GET /jobs": ok({ items: [] }),
    });
    renderApp("/scripts/new");

    await user.click(await screen.findByRole("button", { name: "Add script" }));
    expect(screen.getByText("Enter a name.")).toBeInTheDocument();
    expect(screen.getByText("Enter the script.")).toBeInTheDocument();
    expect(server.callsTo("POST /scripts")).toHaveLength(0);

    await user.type(screen.getByLabelText(/^Name/), "Clear temp");
    await user.selectOptions(screen.getByLabelText("Runs in"), "One site");
    const orgSelect = screen.getByLabelText(/^Organization/);
    // Every organization can hold site scripts; sites are limited to the ones the caller manages.
    expect(within(orgSelect).getAllByRole("option").map((o) => o.textContent)).toEqual(["Choose…", "Northwind Traders", "Contoso Dental Group"]);
    await user.selectOptions(orgSelect, "Northwind Traders");
    const siteSelect = screen.getByLabelText(/^Site/);
    await waitFor(() => expect(within(siteSelect).getAllByRole("option").map((o) => o.textContent)).toEqual(["Choose…", "Head office"]));
    await user.selectOptions(siteSelect, "Head office");
    // New scripts start as Windows PowerShell 5.1; each shell says where it runs and how.
    const shellSelect = screen.getByLabelText("Shell");
    expect(shellSelect).toHaveValue("powershell");
    expect(within(shellSelect).getAllByRole("option").map((o) => o.textContent)).toEqual([
      "Windows PowerShell 5.1",
      "PowerShell 7",
      "Command Prompt (cmd)",
      "Bash",
      "POSIX sh",
      "Python 3",
    ]);
    expect(screen.getByText("Runs on Windows devices.")).toBeInTheDocument();
    expect(screen.getByText(/Windows PowerShell 5\.1 as Local System/)).toBeInTheDocument();
    expect(screen.queryByLabelText("Where PowerShell 7 is missing")).not.toBeInTheDocument();
    // PowerShell 7 says which install it uses, and asks what to do where there is none; the setting goes with the shell.
    await user.selectOptions(shellSelect, "PowerShell 7");
    expect(screen.getByText(/PowerShell 7 as Local System/)).toHaveTextContent("winget installs the Store package unless given --installer-type wix");
    const missing = screen.getByLabelText("Where PowerShell 7 is missing");
    expect(missing).toHaveDisplayValue("Fails the run");
    expect(screen.getByText(/so a script written for PowerShell 7 never runs in 5\.1/)).toBeInTheDocument();
    await user.selectOptions(missing, "Runs in Windows PowerShell 5.1");
    expect(screen.getByText(/Only for a script written to run in both/)).toBeInTheDocument();
    await user.selectOptions(shellSelect, "Command Prompt (cmd)");
    expect(screen.queryByLabelText("Where PowerShell 7 is missing")).not.toBeInTheDocument();
    expect(screen.getByText(/cannot contain %, double quotes or line breaks/)).toBeInTheDocument();
    await user.selectOptions(shellSelect, "POSIX sh");
    expect(screen.getByText("Runs on Linux devices.")).toBeInTheDocument();
    await user.clear(screen.getByLabelText("Timeout"));
    await user.type(screen.getByLabelText("Timeout"), "2");
    await user.selectOptions(screen.getByLabelText("Timeout unit"), "hours");
    await user.type(screen.getByLabelText(/^Body/), "rm -rf /tmp/app-cache");
    expect(screen.getByText("21 bytes of 64 KiB.")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Add script" }));

    await waitFor(() => expect(location()).toBe("/scripts/new1"));
    expect(server.call("POST /scripts").body).toEqual({
      organizationId: "o1",
      siteId: "s1",
      name: "Clear temp",
      description: "",
      shell: "sh",
      pwshFallback: false,
      body: "rm -rf /tmp/app-cache",
      timeoutSeconds: 7200,
      category: "",
    });
    expect(await screen.findByText("Added Clear temp to the library.")).toBeInTheDocument();
  });

  it("shows the server's field errors and refuses oversized scripts", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...baseRoutes(ADMIN),
      ...lists,
      "POST /scripts": fail(422, "validation_failed", "Check the highlighted fields.", { name: "A script with this name already exists here." }),
    });
    renderApp("/scripts/new");
    await user.type(await screen.findByLabelText(/^Name/), "Disk usage");
    await user.type(screen.getByLabelText(/^Body/), "df");
    await user.click(screen.getByRole("button", { name: "Add script" }));
    expect(await screen.findByText("A script with this name already exists here.")).toBeInTheDocument();
    expect(screen.getByLabelText(/^Name/)).toHaveAttribute("aria-invalid", "true");
  });

  it("edits a script, and tells those who may not", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      ...lists,
      "GET /scripts/:id": ok(SCRIPTS[0]),
      "PATCH /scripts/:id": (r) => ok({ ...SCRIPTS[0], ...(r.body as object) }),
      "GET /jobs": ok({ items: [] }),
    });
    const { unmount } = renderApp("/scripts/sc1/edit");
    expect(await screen.findByRole("heading", { name: "Edit Disk usage" })).toBeInTheDocument();
    expect(screen.getByText("All organizations")).toBeInTheDocument();
    expect(screen.queryByLabelText("Runs in")).not.toBeInTheDocument();
    const body = screen.getByLabelText(/^Body/);
    await user.clear(body);
    await user.type(body, "df -h /");
    await user.click(screen.getByRole("button", { name: "Save changes" }));
    await waitFor(() => expect(location()).toBe("/scripts/sc1"));
    expect(server.call("PATCH /scripts/:id").body).toEqual({
      name: "Disk usage",
      description: "Shows free space on every mount.",
      shell: "bash",
      pwshFallback: false,
      body: "df -h /",
      timeoutSeconds: 300,
      category: "",
    });
    unmount();

    installFakeApi({ ...baseRoutes(TECHNICIAN), "GET /scripts/:id": ok({ ...SCRIPTS[1], canEdit: false }) });
    renderApp("/scripts/sc2/edit");
    expect(await screen.findByText("You can run this script but not change it")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Save changes" })).not.toBeInTheDocument();
  });

  it("shows a script with its jobs, and deletes it after the name is typed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      "GET /scripts/:id": ok({ ...SCRIPTS[0], body: "#!/bin/bash\ndf -h\n" }),
      "GET /jobs": ok({ items: [job("j1", "Disk usage")] }),
      "DELETE /scripts/:id": noContent,
      "GET /scripts": scriptList,
      "GET /organizations": lists["GET /organizations"],
    });
    renderApp("/scripts/sc1");
    const code = await screen.findByLabelText("Disk usage script");
    expect(code).toHaveTextContent("1#!/bin/bash");
    expect(code).toHaveTextContent("2df -h");
    expect(screen.getByText("All organizations")).toBeInTheDocument();
    expect(screen.getByText("120 bytes")).toBeInTheDocument();
    expect(await screen.findByRole("link", { name: "Disk usage" })).toHaveAttribute("href", "/jobs/j1");
    expect(server.call("GET /jobs").query.get("scriptId")).toBe("sc1");

    await user.click(screen.getByRole("button", { name: "Delete" }));
    const dialog = await screen.findByRole("dialog", { name: "Delete Disk usage?" });
    const confirm = within(dialog).getByRole("button", { name: "Delete script" });
    expect(confirm).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/Type/), "Disk usage");
    await user.click(confirm);
    await waitFor(() => expect(location()).toBe("/scripts"));
    expect(server.callsTo("DELETE /scripts/:id")).toHaveLength(1);
  });

  it("runs a script on the devices chosen, with arguments", async () => {
    const user = userEvent.setup();
    const linux = { platform: "linux" as const, agent: AGENT, canRunScripts: true };
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      "GET /scripts/:id": ok({ ...SCRIPTS[1], body: "lpstat -p\n" }),
      "GET /jobs": ok({ items: [] }),
      "GET /devices": ok({
        items: [
          device("d1", "PRINT-01", linux),
          device("d2", "PRINT-02", { ...linux, online: false, remoteOnline: false }),
          device("d3", "FRONT-DESK"), // Windows, no agent: listed as excluded
          device("d4", "WAREHOUSE-01", { ...linux, siteId: "s2" }), // another site: not covered
        ],
      }),
      "POST /jobs": (r) => ({ status: 201, body: job("j9", "Restart print spooler", { total: (r.body as { deviceIds: string[] }).deviceIds.length }) }),
      "GET /jobs/:id": ok(job("j9", "Restart print spooler", { runs: [] })),
      "GET /scripts/sc1": fail(404, "not_found", "Not found."),
    });
    renderApp("/scripts/sc2");
    await user.click(await screen.findByRole("button", { name: "Run" }));
    const dialog = await screen.findByRole("dialog", { name: "Run Restart print spooler" });
    const list = await within(dialog).findByRole("list", { name: "Devices" });
    expect(within(list).getAllByRole("checkbox")).toHaveLength(2);
    expect(within(dialog).getByText(/1 other device where it could run is not listed/)).toBeInTheDocument();
    expect(within(list).getByText("Offline")).toBeInTheDocument();

    // Nothing chosen yet.
    await user.click(within(dialog).getByRole("button", { name: "Run" }));
    expect(within(dialog).getByText("Choose at least one device.")).toBeInTheDocument();

    await user.type(within(dialog).getByPlaceholderText(/Filter by name/), "02");
    await user.click(within(dialog).getByRole("checkbox", { name: "All 1 shown" }));
    await user.clear(within(dialog).getByPlaceholderText(/Filter by name/));
    await user.click(within(list).getByRole("checkbox", { name: /PRINT-01/ }));
    expect(within(dialog).getByText("2 devices selected")).toBeInTheDocument();
    await user.type(within(dialog).getByLabelText("Arguments"), "--force{Enter}{Enter}queue one");
    await user.selectOptions(within(dialog).getByLabelText("Wait for offline devices"), "3 days");
    await user.click(within(dialog).getByRole("button", { name: "Run on 2 devices" }));

    await waitFor(() => expect(location()).toBe("/jobs/j9"));
    expect(server.call("POST /jobs").body).toEqual({ scriptId: "sc2", deviceIds: ["d2", "d1"], args: ["--force", "queue one"], timeoutSeconds: 60, waitHours: 72 });
  });

  it("adds a PowerShell 7 script that falls back, shows the setting, and sends a change to it", async () => {
    const user = userEvent.setup();
    const seven = script("sc7", "Uptime", { shell: "pwsh", pwshFallback: true, body: "(Get-Uptime).TotalHours\n" });
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      ...lists,
      "POST /scripts": (r) => ({ status: 201, body: script("sc7", (r.body as Script).name, r.body as Script) }),
      "PATCH /scripts/:id": (r) => ok({ ...seven, ...(r.body as object) }),
      "GET /scripts/:id": ok(seven),
      "GET /jobs": ok({ items: [] }),
    });
    const { unmount } = renderApp("/scripts/new");
    await user.type(await screen.findByLabelText(/^Name/), "Uptime");
    await user.selectOptions(screen.getByLabelText("Shell"), "PowerShell 7");
    await user.selectOptions(screen.getByLabelText("Where PowerShell 7 is missing"), "Runs in Windows PowerShell 5.1");
    await user.type(screen.getByLabelText(/^Body/), "(Get-Uptime).TotalHours");
    await user.click(screen.getByRole("button", { name: "Add script" }));
    await waitFor(() => expect(location()).toBe("/scripts/sc7"));
    expect(server.call("POST /scripts").body).toMatchObject({ shell: "pwsh", pwshFallback: true });
    // The script's page says what happens without PowerShell 7.
    expect(await screen.findByText("Without PowerShell 7")).toBeInTheDocument();
    expect(screen.getByText("Runs in Windows PowerShell 5.1")).toBeInTheDocument();
    expect(screen.getByText("PowerShell 7")).toBeInTheDocument();
    unmount();

    // Editing: turning the fallback off is a change, and is sent.
    renderApp("/scripts/sc7/edit");
    await user.selectOptions(await screen.findByLabelText("Where PowerShell 7 is missing"), "Fails the run");
    await user.click(screen.getByRole("button", { name: "Save changes" }));
    await waitFor(() => expect(server.callsTo("PATCH /scripts/:id")).toHaveLength(1));
    expect(server.call("PATCH /scripts/:id").body).toMatchObject({ shell: "pwsh", pwshFallback: false });
  });

  it("runs a PowerShell 7 script only where the agent can, and warns where it reported none", async () => {
    const user = userEvent.setup();
    const windows = (accepts: string[] | null, powerShell7: boolean | null, powerShell7Blocked?: string) => ({
      platform: "windows" as const,
      agent: { ...AGENT, accepts, powerShell7, powerShell7Blocked },
      canRunScripts: true,
    });
    const why = "PowerShell 7 would load modules from C:\\Program Files\\PowerShell\\Modules, and it can be changed by BUILTIN\\Users: not used.";
    let fallback = false;
    installFakeApi({
      ...baseRoutes(ADMIN),
      "GET /scripts/:id": () => ok(script("sc7", "Uptime", { shell: "pwsh", pwshFallback: fallback, body: "(Get-Uptime).TotalHours\n" })),
      "GET /jobs": ok({ items: [] }),
      "GET /devices": ok({
        items: [
          device("d1", "PC-01", windows(["job.pwsh"], true)),
          device("d2", "PC-02", windows(["job.pwsh"], false)),
          device("d3", "PC-03", windows(["job.pwsh"], null)), // no inventory yet: no warning
          device("d4", "PC-04", windows([], true)), // an agent that cannot
          device("d5", "PC-05", windows(null, null)), // an agent that has not said
          device("d6", "PC-06", windows(["job.pwsh"], false, why)), // found, blocked
        ],
      }),
    });
    const { unmount } = renderApp("/scripts/sc7");
    await user.click(await screen.findByRole("button", { name: "Run" }));
    let dialog = await screen.findByRole("dialog", { name: "Run Uptime" });
    const list = await within(dialog).findByRole("list", { name: "Devices" });
    expect(within(list).getAllByRole("checkbox")).toHaveLength(4);
    expect(within(list).queryByText("PC-04")).not.toBeInTheDocument();
    expect(within(list).queryByText("PC-05")).not.toBeInTheDocument();
    expect(within(dialog).getByText(/2 other devices where it could run are not listed: an agent that cannot run PowerShell 7 scripts yet/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("checkbox", { name: "All" }));
    expect(
      within(dialog).getByText(
        "1 of 4 devices reported no usable PowerShell 7 at their last inventory; this script fails there. 1 of 4 devices have PowerShell 7 found, not usable: what it would load fails the agent's check, or it could not be checked, so this script fails there. Their Hardware tab says why.",
      ),
    ).toBeInTheDocument();
    await user.click(within(list).getByRole("checkbox", { name: /PC-02/ }));
    expect(within(dialog).queryByText(/reported no usable PowerShell 7/)).not.toBeInTheDocument();
    expect(within(dialog).getByText(/^1 of 3 devices have PowerShell 7 found, not usable/)).toBeInTheDocument();
    await user.click(within(list).getByRole("checkbox", { name: /PC-06/ }));
    expect(within(dialog).queryByText(/PowerShell 7 found, not usable/)).not.toBeInTheDocument();
    unmount();

    // A script that falls back says what happens there instead.
    fallback = true;
    renderApp("/scripts/sc7");
    await user.click(await screen.findByRole("button", { name: "Run" }));
    dialog = await screen.findByRole("dialog", { name: "Run Uptime" });
    const devices = await within(dialog).findByRole("list", { name: "Devices" });
    await user.click(within(devices).getByRole("checkbox", { name: /PC-02/ }));
    expect(within(dialog).getByText("The device reported no usable PowerShell 7 at its last inventory; this script runs in Windows PowerShell 5.1 there.")).toBeInTheDocument();
    // Blocked: the fallback does not apply.
    await user.click(within(devices).getByRole("checkbox", { name: /PC-06/ }));
    expect(within(dialog).getByText(/1 of 2 devices have PowerShell 7 found, not usable: .* so this script fails there without running in Windows PowerShell 5\.1\./)).toBeInTheDocument();
    await user.click(within(devices).getByRole("checkbox", { name: /PC-02/ }));
    expect(within(dialog).getByText(`PowerShell 7 was found at the device's last inventory, not usable: ${why} This script fails there.`)).toBeInTheDocument();
  });

  it("warns when a script installs system updates itself while EasyPatch patches devices", async () => {
    const PATCHER = sessionView({ permissions: [...ADMIN.permissions, "patch.view"] });
    const body = "#!/bin/bash\n# Weekly\napt-get update\nDEBIAN_FRONTEND=noninteractive apt-get -y dist-upgrade\n";
    installFakeApi({
      ...baseRoutes(PATCHER),
      ...lists,
      "GET /patching": ok({ configured: true }),
      "GET /scripts/:id": ok({ ...SCRIPTS[0], body }),
      "GET /jobs": ok({ items: [] }),
      "GET /devices": ok({ items: [] }),
    });
    const { unmount } = renderApp("/scripts/sc1");
    const warning = await screen.findByText("This script installs system updates itself");
    const alert = warning.closest("div")?.parentElement as HTMLElement;
    expect(within(alert).getByText(/Line 4 upgrades every package/)).toBeInTheDocument();
    expect(within(alert).getByText("DEBIAN_FRONTEND=noninteractive apt-get -y dist-upgrade")).toBeInTheDocument();
    expect(within(alert).getByRole("link", { name: "Patching" })).toHaveAttribute("href", "/patching");
    unmount();
  });

  it("warns live in the editor, and stops once the line is gone", async () => {
    const user = userEvent.setup();
    const PATCHER = sessionView({ permissions: [...ADMIN.permissions, "patch.view"] });
    const server = installFakeApi({ ...baseRoutes(PATCHER), ...lists, "GET /patching": ok({ configured: true }) });
    renderApp("/scripts/new");
    const editor = await screen.findByLabelText(/^Body/);
    await user.click(editor);
    await user.paste("dnf -y install nginx\ndnf -y upgrade");
    await waitFor(() => expect(server.calls.some((c) => c.path === "/patching")).toBe(true));
    // New scripts start as PowerShell, which has no dnf.
    expect(screen.queryByText("This script installs system updates itself")).not.toBeInTheDocument();
    await user.selectOptions(screen.getByLabelText("Shell"), "Bash");
    expect(await screen.findByText("This script installs system updates itself")).toBeInTheDocument();
    expect(screen.getByText(/Line 2 upgrades every package/)).toBeInTheDocument();
    await user.clear(editor);
    expect(screen.queryByText("This script installs system updates itself")).not.toBeInTheDocument();
  });

  it("does not warn when EasyPatch is not set up", async () => {
    const PATCHER = sessionView({ permissions: [...ADMIN.permissions, "patch.view"] });
    const server = installFakeApi({
      ...baseRoutes(PATCHER),
      "GET /patching": ok({ configured: false }),
      "GET /scripts/:id": ok({ ...SCRIPTS[0], body: "apt-get -y upgrade\n" }),
      "GET /jobs": ok({ items: [] }),
      "GET /devices": ok({ items: [] }),
    });
    renderApp("/scripts/sc1");
    expect(await screen.findByText("This script has not run yet.")).toBeInTheDocument();
    await waitFor(() => expect(server.calls.some((c) => c.path === "/patching")).toBe(true));
    expect(screen.queryByText("This script installs system updates itself")).not.toBeInTheDocument();
  });

  it("says when no device can run a script", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...baseRoutes(TECHNICIAN),
      "GET /scripts/:id": ok({ ...SCRIPTS[0], body: "df\n", canEdit: false }),
      "GET /jobs": ok({ items: [] }),
      "GET /devices": ok({ items: [device("d3", "FRONT-DESK")] }),
    });
    renderApp("/scripts/sc1");
    expect(await screen.findByText("This script has not run yet.")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Delete" })).not.toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "Edit" })).not.toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Run" }));
    expect(await screen.findByText("No devices can run this script")).toBeInTheDocument();
  });
});
