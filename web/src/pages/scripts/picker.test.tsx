import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { ScheduledTask, Script } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes, type FakeRequest } from "../../test/fakeApi";
import { device, job, org, script, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { groupScripts, scriptMatches, scriptOptionLabel, scriptUsableAt } from "./scriptText";

const location = () => screen.getByTestId("location").textContent;

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };

const builtin = (id: string, name: string, extra: Partial<Script> = {}): Script =>
  script(id, name, { builtin: true, canEdit: false, shell: "powershell", category: "Disk and storage", timeoutSeconds: 120, ...extra });

// The library: built-in scripts for both platforms, the installation's own shared scripts, and scripts of two
// organizations and two sites. In the order the server lists them: by name, then shell.
const ACME_INVENTORY = script("o1a", "Acme inventory", { level: "organization", organizationId: "o1", organizationName: "Northwind Traders", shell: "sh", category: "System information" });
const LINUX_DISK = builtin("b2", "Disk space check", { shell: "bash", description: "Lists the size and free space of every mounted file system.\n\nIt takes no arguments." });
const WIN_DISK = builtin("b1", "Disk space check", { description: "Lists the size and free space of every fixed disk volume." });
const FLUSH = script("s2", "Flush DNS", { shell: "powershell", category: "Network" });
const HQ_PRINTERS = script("o1s1", "HQ printers", { level: "site", organizationId: "o1", organizationName: "Northwind Traders", siteId: "s1", siteName: "Head office", shell: "powershell", category: "Printing" });
const OTHER_ORG = script("o2a", "Other organization's script", { level: "organization", organizationId: "o2", organizationName: "Contoso" });
const PING = builtin("b3", "Ping a host", {
  shell: "bash",
  category: "Network",
  favorite: true,
  description: "Sends echo requests to a host.\n\nArguments, each on its own line (name, then value on the next line):\n--host <a host name> (required): The host to ping.",
});
const UPTIME = script("s1", "Uptime", { description: "How long it has been up." });
const WAREHOUSE = script("o1s2", "Warehouse scales", { level: "site", organizationId: "o1", organizationName: "Northwind Traders", siteId: "s2", siteName: "Warehouse" });
const LIBRARY = [ACME_INVENTORY, LINUX_DISK, WIN_DISK, FLUSH, HQ_PRINTERS, OTHER_ORG, PING, UPTIME, WAREHOUSE];
const CATEGORIES = ["System information", "Disk and storage", "Network", "Security", "Printing"];

const ADMIN = sessionView({
  permissions: ["org.view", "site.view", "device.view", "script.view", "script.manage", "script.run", "job.view", "job.manage", "automation.view", "automation.manage"],
});

const TECHNICIAN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "script.view", "script.run", "job.view", "job.manage"] });

/** What a picker's list shows: each group's heading with its options under it. */
function listed(select: HTMLElement): Record<string, string[]> {
  return Object.fromEntries(
    within(select)
      .getAllByRole("group")
      .map((g) => [g.getAttribute("label") ?? "", within(g).getAllByRole("option").map((o) => o.textContent ?? "")]),
  );
}

describe("how a picker lists scripts", () => {
  it("groups them: favourites first, then by category in the library's order, then those without one", () => {
    const groups = groupScripts(LIBRARY, CATEGORIES);
    expect(groups.map((g) => [g.label, g.scripts.map((s) => s.id)])).toEqual([
      ["Your favourites", ["b3"]],
      ["System information", ["o1a"]],
      ["Disk and storage", ["b2", "b1"]],
      ["Network", ["s2"]],
      ["Printing", ["o1s1"]],
      ["Without a category", ["o2a", "s1", "o1s2"]],
    ]);
    // A category the library does not list (a script kept from an older version) comes after those it does.
    const old = script("x", "Old", { category: "Retired category" });
    expect(groupScripts([old, FLUSH], CATEGORIES).map((g) => g.label)).toEqual(["Network", "Retired category"]);
    expect(groupScripts([], CATEGORIES)).toEqual([]);
  });

  it("names an option by its script, its platform where that is not given, and Built-in", () => {
    expect(scriptOptionLabel(UPTIME, false)).toBe("Uptime");
    expect(scriptOptionLabel(UPTIME, true)).toBe("Uptime (Linux)");
    expect(scriptOptionLabel(WIN_DISK, false)).toBe("Disk space check · Built-in");
    expect(scriptOptionLabel(WIN_DISK, true)).toBe("Disk space check (Windows) · Built-in");
    expect(scriptOptionLabel(LINUX_DISK, true)).toBe("Disk space check (Linux) · Built-in");
  });

  it("narrows by every word typed, in the name, category, shell, platform or description", () => {
    const match = (typed: string) => LIBRARY.filter((s) => scriptMatches(s, typed)).map((s) => s.id);
    expect(match("disk")).toEqual(["b2", "b1"]);
    expect(match("DISK windows")).toEqual(["b1"]);
    expect(match("network")).toEqual(["s2", "b3"]);
    expect(match("echo requests")).toEqual(["b3"]);
    expect(match("  ")).toHaveLength(LIBRARY.length);
    expect(match("no such thing")).toEqual([]);
  });

  it("offers at a place what the server accepts there", () => {
    const at = (organizationId: string, siteId?: string) => LIBRARY.filter((s) => scriptUsableAt(s, organizationId, siteId)).map((s) => s.id);
    // A whole organization: the shared scripts and its own, not a site's and not another organization's.
    expect(at("o1")).toEqual(["o1a", "b2", "b1", "s2", "b3", "s1"]);
    // One site: those, and that site's own.
    expect(at("o1", "s1")).toEqual(["o1a", "b2", "b1", "s2", "o1s1", "b3", "s1"]);
    expect(at("o2")).toEqual(["b2", "b1", "s2", "o2a", "b3", "s1"]);
  });
});

describe("the script picker", () => {
  it("in the Run dialog of a device: grouped, narrowed by typing, and the chosen script says what it takes", async () => {
    const user = userEvent.setup();
    const linux = device("d1", "WEB-01", { platform: "linux", agent: AGENT, canRunScripts: true });
    // Nine scripts for the Linux device, as the server lists them for it.
    const more = ["Free memory", "Kernel version", "Listening ports", "Logged-in users", "Mounted file systems", "Open files"].map((name, i) =>
      builtin(`m${i}`, name, { shell: "bash", category: i % 2 ? "Network" : "System information" }),
    );
    const forDevice = [LINUX_DISK, ...more, PING, UPTIME];
    const server = installFakeApi({
      ...baseRoutes(TECHNICIAN),
      ...unreportedRoutes(),
      "GET /script-categories": ok({ items: CATEGORIES }),
      "GET /devices/:id": ok(linux),
      "GET /job-runs": ok({ items: [] }),
      "GET /scripts": (r: FakeRequest) => ok({ items: r.query.get("deviceId") ? forDevice : [] }),
      "POST /jobs": { status: 201, body: job("j5", "Ping a host") },
      "GET /jobs/:id": ok(job("j5", "Ping a host", { runs: [] })),
    });
    renderApp("/devices/d1");
    await user.click(await screen.findByRole("button", { name: "Run script" }));
    const dialog = await screen.findByRole("dialog", { name: "Run a script" });
    const select = await within(dialog).findByLabelText(/^Script/);
    await waitFor(() => expect(Object.keys(listed(select))).toEqual(["Your favourites", "System information", "Disk and storage", "Network", "Without a category"]));
    expect(listed(select)).toEqual({
      "Your favourites": ["Ping a host · Built-in"],
      "System information": ["Free memory · Built-in", "Listening ports · Built-in", "Mounted file systems · Built-in"],
      "Disk and storage": ["Disk space check · Built-in"],
      Network: ["Kernel version · Built-in", "Logged-in users · Built-in", "Open files · Built-in"],
      "Without a category": ["Uptime"],
    });

    // Typing narrows the list; the groups stay.
    const narrow = within(dialog).getByRole("searchbox", { name: "Narrow the list of 9 scripts" });
    await user.type(narrow, "file");
    expect(listed(select)).toEqual({ "System information": ["Mounted file systems · Built-in"], "Disk and storage": ["Disk space check · Built-in"], Network: ["Open files · Built-in"] });
    expect(within(dialog).getByRole("status")).toHaveTextContent("3 scripts of 9 in the list.");
    await user.clear(narrow);
    await user.type(narrow, "zzz");
    expect(within(dialog).getByRole("status")).toHaveTextContent("No script matches.");
    expect(within(select).getAllByRole("option").map((o) => o.textContent)).toEqual(["No script matches what you typed"]);
    await user.clear(narrow);
    await user.type(narrow, "ping");

    // The chosen script: built in, where it runs, and its description with the arguments as a list.
    await user.selectOptions(select, "Ping a host · Built-in");
    expect(within(dialog).getByText("Built-in")).toBeInTheDocument();
    expect(within(dialog).getByText(/Linux · Bash, stops after 2 minutes\./)).toBeInTheDocument();
    expect(within(dialog).getByText("Sends echo requests to a host.")).toBeInTheDocument();
    expect(within(dialog).getByText("--host <a host name> (required)").tagName).toBe("CODE");
    // It stays chosen, and in the list, when something else is typed.
    await user.clear(narrow);
    await user.type(narrow, "uptime");
    expect(select).toHaveValue("b3");
    expect(listed(select)).toEqual({ "Your favourites": ["Ping a host · Built-in"], "Without a category": ["Uptime"] });

    await user.click(within(dialog).getByRole("button", { name: "Run" }));
    await waitFor(() => expect(location()).toBe("/jobs/j5"));
    expect(server.call("POST /jobs").body).toEqual({ scriptId: "b3", deviceIds: ["d1"], args: [], timeoutSeconds: 120, waitHours: 24 });
  });

  it("offers no field to narrow a short list", async () => {
    const user = userEvent.setup();
    const linux = device("d1", "WEB-01", { platform: "linux", agent: AGENT, canRunScripts: true });
    installFakeApi({
      ...baseRoutes(TECHNICIAN),
      ...unreportedRoutes(),
      "GET /devices/:id": ok(linux),
      "GET /job-runs": ok({ items: [] }),
      "GET /scripts": ok({ items: [LINUX_DISK, UPTIME] }),
    });
    renderApp("/devices/d1");
    await user.click(await screen.findByRole("button", { name: "Run script" }));
    const dialog = await screen.findByRole("dialog", { name: "Run a script" });
    await within(dialog).findByLabelText(/^Script/);
    expect(within(dialog).queryByRole("searchbox")).not.toBeInTheDocument();
  });

  const task = (extra: Partial<ScheduledTask> = {}): ScheduledTask => ({
    id: "t1",
    organizationId: "o1",
    organizationName: "Northwind Traders",
    siteId: null,
    siteName: "",
    name: "Nightly check",
    schedule: { kind: "daily", at: "03:00" },
    stepKind: "script",
    step: {},
    scriptId: "gone",
    scriptName: "",
    scriptSha256: "a".repeat(64),
    scriptChanged: false,
    scriptCurrentSha256: "",
    scriptMissing: true,
    scriptArgs: [],
    targets: { deviceIds: [] },
    timezone: "UTC",
    missedRunRule: "skip",
    waitHours: 24,
    windowId: null,
    windowName: "",
    staggerMinutes: 0,
    onlyIfOnline: false,
    ownerId: "u-alex",
    ownerEmail: "alex@example.com",
    needsApproval: false,
    approved: true,
    approvedAt: null,
    approvedByEmail: "",
    state: "active",
    nextRunAt: "2026-11-02T03:00:00Z",
    lastRunAt: null,
    createdAt: "2026-11-01T10:00:00Z",
    updatedAt: "2026-11-01T10:00:00Z",
    canEdit: true,
    ...extra,
  });

  function scheduledRoutes(tasks: ScheduledTask[]) {
    return {
      ...baseRoutes(ADMIN),
      "GET /script-categories": ok({ items: CATEGORIES }),
      "GET /organizations": ok({ items: [org("o1", "Northwind Traders"), org("o2", "Contoso")] }),
      "GET /sites": (r: FakeRequest) => ok({ items: [site("s1", "o1", "Head office"), site("s2", "o1", "Warehouse")].filter((s) => s.organizationId === r.query.get("organizationId")) }),
      "GET /organizations/:id/maintenance-windows": ok({ windows: [] }),
      "GET /scheduled-tasks": ok({ items: tasks }),
      "GET /scripts": ok({ items: LIBRARY }),
    };
  }

  it("in a scheduled task's form: the shared scripts, built in or not, beside the organization's and the site's own", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...scheduledRoutes([]),
      "POST /scheduled-tasks": (r: FakeRequest) => ({ status: 201, body: task({ ...(r.body as Partial<ScheduledTask>), scriptMissing: false, scriptName: "Disk space check" }) }),
    });
    renderApp("/scheduled");
    await user.click(await screen.findByRole("button", { name: "New scheduled task" }));
    const dialog = await screen.findByRole("dialog", { name: "New scheduled task" });
    const select = within(dialog).getByLabelText(/^Script/);
    expect(select).toBeDisabled();

    await user.type(within(dialog).getByLabelText(/^Name/), "Disk check, nightly");
    await user.selectOptions(within(dialog).getByLabelText(/^Organization/), "Northwind Traders");
    // For the whole organization: the shared scripts with their platform, and the organization's own.
    await waitFor(() =>
      expect(listed(select)).toEqual({
        "Your favourites": ["Ping a host (Linux) · Built-in"],
        "System information": ["Acme inventory (Linux)"],
        "Disk and storage": ["Disk space check (Linux) · Built-in", "Disk space check (Windows) · Built-in"],
        Network: ["Flush DNS (Windows)"],
        "Without a category": ["Uptime (Linux)"],
      }),
    );
    expect(select).toBeEnabled();
    // The whole library is asked for once the organization is known; what does not fit is left out here.
    expect(server.callsTo("GET /scripts").some((c) => c.query.toString() === "")).toBe(true);

    // For one site, that site's own scripts too, and no other site's.
    await user.selectOptions(within(dialog).getByLabelText(/^Site/), "Head office");
    await waitFor(() => expect(listed(select).Printing).toEqual(["HQ printers (Windows)"]));
    expect(JSON.stringify(listed(select))).not.toMatch(/Warehouse scales|Other organization/);

    await user.selectOptions(select, "Disk space check (Windows) · Built-in");
    expect(within(dialog).getByText("Built-in")).toBeInTheDocument();
    expect(within(dialog).getByText(/Windows · Windows PowerShell 5\.1, stops after 2 minutes\./)).toBeInTheDocument();
    expect(within(dialog).getByText("Lists the size and free space of every fixed disk volume.")).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("POST /scheduled-tasks")).toHaveLength(1));
    expect(server.call("POST /scheduled-tasks").body).toMatchObject({ name: "Disk check, nightly", organizationId: "o1", siteId: "s1", stepKind: "script", scriptId: "b1" });
  });

  it("says on a task that its script no longer exists, and takes another", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...scheduledRoutes([task(), task({ id: "t2", name: "Weekly ping", scriptId: "b3", scriptName: "Ping a host", scriptMissing: false })]),
      "PATCH /scheduled-tasks/:id": (r: FakeRequest) => ok(task({ ...(r.body as Partial<ScheduledTask>), scriptMissing: false })),
    });
    renderApp("/scheduled");
    const row = (await screen.findByText("Nightly check")).closest("tr") as HTMLElement;
    expect(within(row).getByText("Script no longer exists")).toHaveAttribute("title", expect.stringMatching(/a built-in script that this version of EasyRMM no longer has/));
    // Nothing to open: the script is gone.
    expect(within(row).queryByRole("link", { name: "Script removed" })).not.toBeInTheDocument();
    const other = screen.getByText("Weekly ping").closest("tr") as HTMLElement;
    expect(within(other).queryByText("Script no longer exists")).not.toBeInTheDocument();
    expect(within(other).getByRole("link", { name: "Ping a host" })).toHaveAttribute("href", "/scripts/b3");

    await user.click(within(row).getByRole("button", { name: "Edit Nightly check" }));
    const dialog = await screen.findByRole("dialog", { name: "Edit Nightly check" });
    expect(within(dialog).getByText("The script no longer exists")).toBeInTheDocument();
    expect(within(dialog).getByText(/Its runs fail until you choose another script and save the task\./)).toBeInTheDocument();
    const select = within(dialog).getByLabelText(/^Script/);
    expect(select).toHaveValue("gone");
    expect(within(select).getByRole("option", { name: "The script that no longer exists" })).toBeInTheDocument();
    await waitFor(() => expect(Object.keys(listed(select))).toContain("Disk and storage"));
    await user.selectOptions(select, "Disk space check (Linux) · Built-in");
    expect(within(dialog).queryByText("The script no longer exists")).not.toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PATCH /scheduled-tasks/:id")).toHaveLength(1));
    expect(server.call("PATCH /scheduled-tasks/:id").body).toMatchObject({ scriptId: "b2" });
  });

  it("in an automation's Run script step: the shared scripts beside the organization's own", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      "GET /script-categories": ok({ items: CATEGORIES }),
      "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
      "GET /scripts": ok({ items: LIBRARY }),
      "GET /automations/:id": ok({
        id: "w1",
        organizationId: "o1",
        name: "Disk alerts",
        description: "",
        graph: { nodes: [], edges: [] },
        enabled: false,
        createdBy: "u1",
        createdAt: "2026-11-01T10:00:00Z",
        updatedAt: "2026-11-02T10:00:00Z",
        canManage: true,
      }),
    });
    renderApp("/automations/w1");
    await screen.findByText("Start with a trigger: add one from the left.");
    await user.click(screen.getByRole("button", { name: "Add action" }));
    await user.selectOptions(await screen.findByLabelText("Do this"), "run_script");
    const select = await screen.findByLabelText(/^Script/);
    // The organization's scripts with its sites', and every shared one; not another organization's.
    await waitFor(() =>
      expect(listed(select)).toEqual({
        "Your favourites": ["Ping a host (Linux) · Built-in"],
        "System information": ["Acme inventory (Linux)"],
        "Disk and storage": ["Disk space check (Linux) · Built-in", "Disk space check (Windows) · Built-in"],
        Network: ["Flush DNS (Windows)"],
        Printing: ["HQ printers (Windows)"],
        "Without a category": ["Uptime (Linux)", "Warehouse scales (Linux)"],
      }),
    );
    expect(within(select).getAllByRole("option")[0]).toHaveTextContent("Choose a script");
    expect(server.callsTo("GET /scripts").some((c) => c.query.toString() === "")).toBe(true);

    await user.selectOptions(select, "Ping a host (Linux) · Built-in");
    // The step holds the script, and the panel says what the script takes.
    expect(select).toHaveValue("b3");
    expect(screen.getByText("--host <a host name> (required)").tagName).toBe("CODE");
    expect(screen.getByText(/Linux · Bash, stops after 2 minutes\./)).toBeInTheDocument();
  });
});
