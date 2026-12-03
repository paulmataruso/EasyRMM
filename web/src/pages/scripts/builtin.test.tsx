import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Script } from "../../api/types";
import { actionLabel, auditTarget } from "../../components/StatusBadges";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../test/fakeApi";
import { auditEntry, device, org, script, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const location = () => screen.getByTestId("location").textContent;

/** A built-in script's description as the library composes it: a summary, what it does to the computer, its arguments. */
const DESCRIPTION = [
  "Lists the size and free space of every fixed disk volume.",
  "Check: read-only. The run fails (exit code 1) when a volume has less free space than the threshold.",
  "Arguments, each on its own line (name, then value on the next line):\n" +
    "-ThresholdPercent <a number from 1 to 99>: The least free space, in percent of the volume, that is still fine. Default: 10.\n" +
    "-WhatIf: Only says what it would do.",
].join("\n\n");

const builtin = (id: string, name: string, extra: Partial<Script> = {}): Script =>
  script(id, name, { builtin: true, canEdit: false, shell: "powershell", category: "Disk and storage", timeoutSeconds: 120, ...extra });

const WIN_DISK = builtin("b1", "Disk space check", { description: DESCRIPTION, body: "Get-Volume\n" });
const LINUX_DISK = builtin("b2", "Disk space check", { shell: "bash", description: "Lists the size and free space of every mounted file system.\n\nIt takes no arguments.", body: "df -h\n" });
const PING = builtin("b3", "Ping", { category: "Network", description: "Sends echo requests to a host.", body: "Test-Connection $args[0]\n" });
const OWN = script("s1", "Restart print spooler", { shell: "powershell", category: "Printing", description: "Restarts the spooler.", body: "Restart-Service Spooler\n" });
const OWN_PLAIN = script("s2", "Uptime", { description: "How long it has been up.", body: "uptime\n" });
const ALL = [LINUX_DISK, WIN_DISK, PING, OWN, OWN_PLAIN];

const ADMIN = sessionView({
  permissions: ["org.view", "site.view", "site.manage", "device.view", "script.view", "script.manage", "script.run", "job.view", "job.manage"],
});
const TECHNICIAN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "script.view", "script.run", "job.view"] });

/** The library as the server filters it: by source and by category. The platform is the console's to narrow. */
function scriptList(r: FakeRequest) {
  const source = r.query.get("source");
  const category = r.query.get("category");
  return ok({
    items: ALL.filter((s) => (!source || (source === "builtin") === s.builtin) && (!category || s.category === category)).map(({ body: _body, ...rest }) => rest),
  });
}

function routes(session = ADMIN) {
  return {
    ...baseRoutes(session),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /scripts": scriptList,
    "GET /scripts/:id": (r: FakeRequest) => ok(ALL.find((s) => s.id === r.params.id)),
    "GET /jobs": ok({ items: [] }),
  };
}

/** The names in the table, in order, each with "Built-in" after it where the row has the badge. */
function rows(): string[] {
  return within(screen.getByRole("table"))
    .getAllByRole("row")
    .slice(1)
    .map((row) => `${within(row).getByRole("link").textContent}${within(row).queryByText("Built-in") ? " [Built-in]" : ""}`);
}

const options = (label: string) =>
  within(screen.getByLabelText(label))
    .getAllByRole("option")
    .map((o) => o.textContent);

describe("the built-in script library", () => {
  it("lists built-in scripts with the installation's own, each with its category and a badge", async () => {
    installFakeApi(routes());
    renderApp("/scripts");

    await screen.findByRole("table");
    expect(rows()).toEqual(["Disk space check [Built-in]", "Disk space check [Built-in]", "Ping [Built-in]", "Restart print spooler", "Uptime"]);
    expect(within(screen.getByRole("main")).getByText("5 scripts")).toBeInTheDocument();
    const table = screen.getByRole("table");
    expect(within(table).getByRole("columnheader", { name: "Category" })).toBeInTheDocument();
    const windowsRow = within(table).getAllByRole("row")[2] as HTMLElement;
    expect(within(windowsRow).getByRole("cell", { name: "Disk and storage" })).toBeInTheDocument();
    expect(within(windowsRow).getByText("Windows PowerShell 5.1")).toBeInTheDocument();
    // The list has room for what the script does, not for the whole description.
    expect(within(windowsRow).getByText("Lists the size and free space of every fixed disk volume.")).toBeInTheDocument();
    expect(within(windowsRow).queryByText(/ThresholdPercent/)).not.toBeInTheDocument();
    // A script without a category says so with a dash.
    const plain = within(table).getAllByRole("row")[5] as HTMLElement;
    expect(within(plain).getByRole("cell", { name: "—" })).toBeInTheDocument();
    // The filters offer what the server and the scripts' shells have.
    expect(options("Source")).toEqual(["All", "Built-in", "Yours"]);
    await waitFor(() => expect(options("Category")).toEqual(["All", "System information", "Disk and storage", "Network", "Security", "Printing"]));
    expect(options("Platform")).toEqual(["All", "Windows", "Linux"]);
  });

  it("narrows the list by source, category and platform, and keeps the filters in the address", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/scripts");
    await screen.findByRole("table");
    const last = () => server.callsTo("GET /scripts").at(-1)?.query;

    await user.selectOptions(screen.getByLabelText("Source"), "Built-in");
    await waitFor(() => expect(rows()).toEqual(["Disk space check [Built-in]", "Disk space check [Built-in]", "Ping [Built-in]"]));
    expect(last()?.get("source")).toBe("builtin");
    expect(location()).toBe("/scripts?source=builtin");

    await user.selectOptions(screen.getByLabelText("Category"), "Disk and storage");
    await waitFor(() => expect(rows()).toEqual(["Disk space check [Built-in]", "Disk space check [Built-in]"]));
    expect(last()?.get("category")).toBe("Disk and storage");
    expect(location()).toBe("/scripts?source=builtin&category=Disk+and+storage");

    // The platform follows from the shell: nothing new is asked of the server.
    const asked = server.callsTo("GET /scripts").length;
    await user.selectOptions(screen.getByLabelText("Platform"), "Linux");
    await waitFor(() => expect(rows()).toEqual(["Disk space check [Built-in]"]));
    expect(within(screen.getByRole("table")).getByText("Bash")).toBeInTheDocument();
    expect(within(screen.getByRole("main")).getByText("1 script")).toBeInTheDocument();
    expect(location()).toBe("/scripts?source=builtin&category=Disk+and+storage&platform=linux");
    expect(server.callsTo("GET /scripts")).toHaveLength(asked);
    expect(last()?.has("platform")).toBe(false);

    await user.selectOptions(screen.getByLabelText("Source"), "Yours");
    expect(await screen.findByText("No scripts match these filters")).toBeInTheDocument();
    expect(last()?.get("source")).toBe("custom");

    // Back to everything.
    await user.selectOptions(screen.getByLabelText("Source"), "All");
    await user.selectOptions(screen.getByLabelText("Category"), "All");
    await user.selectOptions(screen.getByLabelText("Platform"), "All");
    await waitFor(() => expect(rows()).toHaveLength(5));
    expect(location()).toBe("/scripts");
    expect(last()?.has("source")).toBe(false);
    expect(last()?.has("category")).toBe(false);
  });

  it("opens a filtered library from its link, and leaves out what a link cannot ask for", async () => {
    const server = installFakeApi(routes());
    const { unmount } = renderApp("/scripts?source=custom&category=Printing&platform=windows");
    await waitFor(() => expect(rows()).toEqual(["Restart print spooler"]));
    expect(screen.getByLabelText("Source")).toHaveValue("custom");
    expect(screen.getByLabelText("Category")).toHaveValue("Printing");
    expect(screen.getByLabelText("Platform")).toHaveValue("windows");
    // The page's own request (the menu's tree asks for every script, without filters).
    const asked = (api: typeof server) => api.callsTo("GET /scripts").map((c) => c.query.toString()).filter((q) => q !== "");
    expect(asked(server)).toEqual(["source=custom&category=Printing"]);
    unmount();

    // A category this version does not list stays chosen, so that the filter can be seen and taken off.
    const again = installFakeApi(routes());
    renderApp("/scripts?source=vendor&platform=mac&category=Retired");
    expect(await screen.findByText("No scripts match these filters")).toBeInTheDocument();
    expect(screen.getByLabelText("Source")).toHaveValue("");
    expect(screen.getByLabelText("Platform")).toHaveValue("");
    expect(screen.getByLabelText("Category")).toHaveValue("Retired");
    expect(asked(again)).toEqual(["category=Retired"]);
  });

  it("stars a built-in script like any other", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(), "PUT /scripts/:id/favorite": ok({ ...PING, favorite: true }) });
    renderApp("/scripts");
    await user.click(await screen.findByRole("button", { name: "Add Ping to your favourites" }));
    await waitFor(() => expect(server.call("PUT /scripts/:id/favorite").path).toBe("/scripts/b3/favorite"));
    expect(location()).toBe("/scripts");
  });

  it("shows a built-in script read-only, with its description as written, and runs it", async () => {
    const user = userEvent.setup();
    const linux = device("d1", "WEB-01", { platform: "linux" });
    installFakeApi({
      ...routes(),
      // Even if a server said it could be edited, a built-in script's page offers no way to.
      "GET /scripts/:id": ok({ ...WIN_DISK, canEdit: true }),
      "GET /devices": ok({ items: [linux] }),
    });
    renderApp("/scripts/b1");

    expect(await screen.findByRole("heading", { name: "Disk space check" })).toBeInTheDocument();
    const main = screen.getByRole("main");
    expect(within(main).getByText("This is a built-in script")).toBeInTheDocument();
    expect(within(main).getByText(/It comes with EasyRMM and is updated when EasyRMM is upgraded, so it cannot be changed or deleted here\./)).toHaveTextContent(
      "Duplicate makes a version of your own that you can change; an upgrade never touches it.",
    );
    expect(within(main).queryByRole("link", { name: "Edit" })).not.toBeInTheDocument();
    expect(within(main).queryByRole("button", { name: "Delete" })).not.toBeInTheDocument();
    expect(within(main).getByRole("link", { name: "Duplicate" })).toHaveAttribute("href", "/scripts/new?from=b1");
    expect(within(main).getByRole("button", { name: "Add Disk space check to your favourites" })).toBeInTheDocument();
    expect(within(main).getAllByText("Built-in").length).toBeGreaterThan(0);
    expect(within(main).getByText("Built-in (comes with EasyRMM)")).toBeInTheDocument();
    expect(within(main).getByText("Disk and storage")).toBeInTheDocument();
    expect(within(main).getByText("Windows")).toBeInTheDocument();

    // The description: each paragraph by itself, and the arguments as a list with each option as it is typed.
    const about = (within(main).getByRole("heading", { name: "Description" }).closest("section") ?? main) as HTMLElement;
    expect(within(about).getByText("Lists the size and free space of every fixed disk volume.").tagName).toBe("P");
    expect(within(about).getByText(/^Check: read-only\./).tagName).toBe("P");
    expect(within(about).getByText("Arguments, each on its own line (name, then value on the next line):").tagName).toBe("P");
    const items = within(about).getAllByRole("listitem");
    expect(items.map((li) => li.textContent)).toEqual([
      "-ThresholdPercent <a number from 1 to 99>: The least free space, in percent of the volume, that is still fine. Default: 10.",
      "-WhatIf: Only says what it would do.",
    ]);
    expect(within(items[0] as HTMLElement).getByText("-ThresholdPercent <a number from 1 to 99>").tagName).toBe("CODE");
    expect(within(items[1] as HTMLElement).getByText("-WhatIf").tagName).toBe("CODE");
    expect(screen.getByLabelText("Disk space check script")).toHaveTextContent("1Get-Volume");

    // Run is there as for any script, and the dialog says what to type.
    await user.click(within(main).getByRole("button", { name: "Run" }));
    const dialog = await screen.findByRole("dialog", { name: "Run Disk space check" });
    expect(within(dialog).getAllByRole("listitem")).toHaveLength(2);
    expect(within(dialog).getByText("-ThresholdPercent <a number from 1 to 99>")).toBeInTheDocument();
    expect(within(dialog).getByLabelText("Arguments")).toBeInTheDocument();
  });

  it("tells someone who cannot write scripts who can make a version of a built-in script", async () => {
    installFakeApi(routes(TECHNICIAN));
    renderApp("/scripts/b3");
    expect(await screen.findByText("This is a built-in script")).toBeInTheDocument();
    expect(screen.getByText(/An administrator can duplicate it to make a version of your own\./)).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "Duplicate" })).not.toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Run" })).toBeInTheDocument();
  });

  it("shows the installation's own script as before, with Duplicate beside Edit", async () => {
    installFakeApi(routes());
    renderApp("/scripts/s1");
    expect(await screen.findByRole("heading", { name: "Restart print spooler" })).toBeInTheDocument();
    const main = screen.getByRole("main");
    expect(within(main).queryByText("This is a built-in script")).not.toBeInTheDocument();
    expect(within(main).queryByText("Built-in")).not.toBeInTheDocument();
    expect(within(main).getByRole("link", { name: "Edit" })).toHaveAttribute("href", "/scripts/s1/edit");
    expect(within(main).getByRole("button", { name: "Delete" })).toBeInTheDocument();
    expect(within(main).getByRole("link", { name: "Duplicate" })).toHaveAttribute("href", "/scripts/new?from=s1");
    expect(within(main).getByText("Yours")).toBeInTheDocument();
    expect(within(main).getByText("Printing")).toBeInTheDocument();
    expect(within(main).getByText("Restarts the spooler.").tagName).toBe("P");
  });

  it("duplicates a built-in script into the new-script form, filled in, as a script of one's own", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "POST /scripts": (r) => ({ status: 201, body: script("new1", (r.body as Script).name, r.body as Partial<Script>) }),
    });
    renderApp("/scripts/b1");
    await user.click(await screen.findByRole("link", { name: "Duplicate" }));

    expect(await screen.findByRole("heading", { name: "New script" })).toBeInTheDocument();
    expect(location()).toBe("/scripts/new?from=b1");
    expect(screen.getByText(/A copy of Disk space check, a built-in script\./)).toBeInTheDocument();
    expect(screen.getByLabelText(/^Name/)).toHaveValue("Copy of Disk space check");
    expect(screen.getByLabelText("Description")).toHaveValue(DESCRIPTION);
    expect(screen.getByLabelText("Shell")).toHaveValue("powershell");
    expect(screen.getByLabelText("Timeout")).toHaveValue(2);
    expect(screen.getByLabelText("Timeout unit")).toHaveValue("minutes");
    expect(screen.getByLabelText("Category")).toHaveValue("Disk and storage");
    expect(screen.getByLabelText(/^Body/)).toHaveValue("Get-Volume\n");
    // Where it runs is chosen here, as for any new script.
    expect(screen.getByLabelText("Runs in")).toHaveValue("shared");
    await user.selectOptions(screen.getByLabelText("Runs in"), "One organization");
    await user.selectOptions(screen.getByLabelText(/^Organization/), "Northwind Traders");
    await user.click(screen.getByRole("button", { name: "Add script" }));

    await waitFor(() => expect(location()).toBe("/scripts/new1"));
    expect(server.call("POST /scripts").body).toEqual({
      organizationId: "o1",
      siteId: null,
      name: "Copy of Disk space check",
      description: DESCRIPTION,
      shell: "powershell",
      pwshFallback: false,
      body: "Get-Volume\n",
      timeoutSeconds: 120,
      category: "Disk and storage",
    });
    // Nothing was asked of the built-in script itself.
    expect(server.callsTo("PATCH /scripts/:id")).toHaveLength(0);
  });

  it("duplicates one's own script too, and offers no form to edit a built-in one", async () => {
    installFakeApi(routes());
    const { unmount } = renderApp("/scripts/new?from=s1");
    expect(await screen.findByLabelText(/^Name/)).toHaveValue("Copy of Restart print spooler");
    expect(screen.getByText(/^A copy of Restart print spooler\. Change what you need/)).toBeInTheDocument();
    expect(screen.getByLabelText("Category")).toHaveValue("Printing");
    expect(screen.getByLabelText(/^Body/)).toHaveValue("Restart-Service Spooler\n");
    expect(screen.getByRole("link", { name: "Cancel" })).toHaveAttribute("href", "/scripts/s1");
    unmount();

    installFakeApi(routes());
    renderApp("/scripts/b1/edit");
    expect(await screen.findByText("This is a built-in script")).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Duplicate it" })).toHaveAttribute("href", "/scripts/new?from=b1");
    expect(screen.queryByRole("button", { name: "Save changes" })).not.toBeInTheDocument();
    expect(screen.queryByLabelText(/^Body/)).not.toBeInTheDocument();
  });

  it("says in the audit log what a start of the server did to the built-in scripts", () => {
    const entry = auditEntry(7, "script.builtin_sync", {
      actorType: "system",
      actorId: undefined,
      actorLabel: "script-library",
      targetType: "script",
      targetId: "",
      details: { added: 3, updated: 1, removed: 0, total: 212, updatedKeys: ["win.disk.space-check"] },
    });
    expect(actionLabel(entry.action, entry.details)).toBe("Brought the built-in scripts up to this version");
    expect(auditTarget(entry)).toBe("3 added, 1 updated, 0 removed");
    expect(auditTarget({ ...entry, details: null })).toBe("0 added, 0 updated, 0 removed");
    expect(auditTarget({ ...entry, details: { added: 0, updated: 2, removed: 1, repinned: 3, orphaned: 1 } })).toBe(
      "0 added, 2 updated, 1 removed; 3 scheduled tasks moved to the new text, 1 left without a script",
    );
    expect(auditTarget({ ...entry, details: { added: 0, updated: 1, removed: 0, repinned: 1 } })).toBe("0 added, 1 updated, 0 removed; 1 scheduled task moved to the new text");
  });

  it("gives a script a category in the form, and keeps one the list no longer has", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "POST /scripts": (r) => ({ status: 201, body: script("new2", (r.body as Script).name, r.body as Partial<Script>) }),
      "PATCH /scripts/:id": (r) => ok({ ...OWN, ...(r.body as object) }),
    });
    const { unmount } = renderApp("/scripts/new");
    await user.type(await screen.findByLabelText(/^Name/), "Flush DNS");
    await user.type(screen.getByLabelText(/^Body/), "Clear-DnsClientCache");
    await waitFor(() => expect(options("Category")).toEqual(["None", "System information", "Disk and storage", "Network", "Security", "Printing"]));
    expect(screen.getByLabelText("Category")).toHaveValue("");
    await user.selectOptions(screen.getByLabelText("Category"), "Network");
    await user.click(screen.getByRole("button", { name: "Add script" }));
    await waitFor(() => expect(server.callsTo("POST /scripts")).toHaveLength(1));
    expect(server.call("POST /scripts").body).toMatchObject({ name: "Flush DNS", category: "Network" });
    unmount();

    const edit = installFakeApi({
      ...routes(),
      "GET /scripts/:id": ok({ ...OWN, category: "Retired category" }),
      "PATCH /scripts/:id": (r) => ok({ ...OWN, ...(r.body as object) }),
    });
    renderApp("/scripts/s1/edit");
    expect(await screen.findByRole("heading", { name: "Edit Restart print spooler" })).toBeInTheDocument();
    await waitFor(() => expect(options("Category")).toContain("Retired category"));
    expect(screen.getByLabelText("Category")).toHaveValue("Retired category");
    await user.selectOptions(screen.getByLabelText("Category"), "None");
    await user.click(screen.getByRole("button", { name: "Save changes" }));
    await waitFor(() => expect(edit.callsTo("PATCH /scripts/:id")).toHaveLength(1));
    expect(edit.call("PATCH /scripts/:id").body).toMatchObject({ name: "Restart print spooler", category: "" });
  });
});
