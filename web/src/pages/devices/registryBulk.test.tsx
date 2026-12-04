import { describe, expect, it } from "vitest";
import { act, fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Permission, TargetCounts } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device, history, inventory, job, metrics, org, script, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// ADR-0067's bulk change on ADR-0064's targets, in the console: the dialog from the registry editor, from the devices
// list and from the tree's right-click menu, and "Undo on all" on the job's page.

const AGENT = { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-03T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const PC = device("d1", "PC-12", { platform: "windows", agent: AGENT, online: true, siteId: "s1", siteName: "Head office", organizationId: "o1", organizationName: "Northwind Traders" });
const PC2 = device("d2", "PC-13", { platform: "windows", agent: AGENT, online: true, siteId: "s1", siteName: "Head office", organizationId: "o1", organizationName: "Northwind Traders" });
const VIEW: Permission[] = ["org.view", "site.view", "device.view", "log.view", "registry.view", "job.view", "script.view", "alert.view", "patch.view"];
const EDITOR = sessionView({ isSuperAdmin: false, permissions: [...VIEW, "job.view_sensitive", "registry.edit"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: VIEW });

const COUNTS: TargetCounts = {
  kind: "site",
  id: "s1",
  label: "Site Head office",
  selected: 5,
  willRun: 3,
  leftOut: [
    { reason: "platform", count: 1, text: "1 is not a Windows device" },
    { reason: "no_agent", count: 1, text: "1 has no agent" },
  ],
  summary: "5 devices: 3 will run it; 1 is not a Windows device; 1 has no agent.",
};

const LIST = {
  state: "reported", complete: true, runStatus: "succeeded", hive: "HKLM", view: "64", readAt: "2026-12-03T10:00:00Z", kind: "registry_query", op: "list", path: ["SOFTWARE", "Vendor"],
  key: { kernel: "\\REGISTRY\\MACHINE\\SOFTWARE\\Vendor", subkeys: 0, values: 1, readAt: "2026-12-03T10:00:00Z" }, subkeys: [], values: [{ name: "Count", type: 4, size: 4, number: 3 }], end: { complete: true, elapsedMs: 5 },
};

function routes(session: ReturnType<typeof sessionView>, handlers: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    ...unreportedRoutes(),
    "GET /devices/:id": ok(PC),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "POST /devices/:id/registry/query": ok({ jobId: "j1", runId: "r-list", op: "list", hive: "HKLM", view: "64", path: ["SOFTWARE", "Vendor"], expiresAt: "2026-12-03T10:02:00Z" }),
    "GET /job-runs/:id/result": ok(LIST),
    "GET /devices/:id/registry/changes": ok([]),
    "GET /job-runs": ok({ items: [] }),
    "GET /patching": ok({ configured: false }),
    "POST /job-targets/preview": ok(COUNTS),
    ...handlers,
  } as Parameters<typeof installFakeApi>[0];
}

describe("the bulk change dialog", () => {
  it("counts a site, shows who is left out, and runs only with the number typed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(EDITOR, {
        "POST /registry/bulk-change": ok({ jobId: "j7", runs: [], devices: 3, items: 1, protected: false, expiresAt: "2026-12-03T11:00:00Z" }),
        "POST /jobs/:id/registry/undo-all": ok({ undone: [{ runId: "u1", deviceId: "d1" }], skipped: [{ runId: "r2", deviceId: "d2", reason: "That change was not made." }] }),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await user.type(await screen.findByLabelText("Address"), "HKLM\\SOFTWARE\\Vendor{enter}");
    await screen.findByText("Count");
    await user.click(screen.getByRole("button", { name: "Change on many devices…" }));
    const dialog = await screen.findByRole("dialog", { name: "Change the registry on many devices" });

    // The site is offered first (the device has no group), with what it resolves to.
    await within(dialog).findByText(COUNTS.summary);
    expect(server.call("POST /job-targets/preview").body).toEqual({ selection: { kind: "site", id: "s1" }, purpose: "registry" });
    expect(within(dialog).getByLabelText("Key")).toHaveValue("SOFTWARE\\Vendor");
    await user.type(within(dialog).getByLabelText("Value name"), "Level");
    await user.selectOptions(within(dialog).getByLabelText("Type"), "4");
    await user.clear(within(dialog).getByLabelText("Data"));
    await user.type(within(dialog).getByLabelText("Data"), "5");

    // A wrong number does not enable it; the number of devices that will run it does.
    await user.type(within(dialog).getByLabelText(/Type 3, the number of devices/), "5");
    expect(within(dialog).getByRole("button", { name: "Change 3 devices" })).toBeDisabled();
    await user.clear(within(dialog).getByLabelText(/Type 3, the number of devices/));
    await user.type(within(dialog).getByLabelText(/Type 3, the number of devices/), "3");
    await user.click(within(dialog).getByRole("button", { name: "Change 3 devices" }));
    await waitFor(() => expect(server.call("POST /registry/bulk-change").body).toEqual({
      selection: { kind: "site", id: "s1" }, hive: "HKLM", view: "64", confirmCount: 3,
      items: [{ action: "set_value", path: ["SOFTWARE", "Vendor"], name: "Level", type: 4, value: { number: 5 } }],
    }));
    await within(dialog).findByText("Started on 3 devices");
    expect(within(dialog).getByRole("link", { name: /Follow it on the job’s page/ })).toHaveAttribute("href", "/jobs/j7");

    // Undo on all: the number typed again.
    await user.click(within(dialog).getByRole("button", { name: "Undo on all" }));
    const undo = await screen.findByRole("dialog", { name: "Undo on all devices" });
    expect(within(undo).getByRole("button", { name: "Undo on all" })).toBeDisabled();
    await user.type(within(undo).getByLabelText(/Type 3, the number of devices/), "3");
    await user.click(within(undo).getByRole("button", { name: "Undo on all" }));
    await waitFor(() => expect(server.call("POST /jobs/:id/registry/undo-all").body).toEqual({ confirmCount: 3, anyway: false }));
    expect(await within(undo).findByText("Undo started on 1 device")).toBeInTheDocument();
    expect(within(undo).getByText(/That change was not made\./)).toBeInTheDocument();
  });

  it("shows the new counts when the selection changed, and asks for the number again", async () => {
    const user = userEvent.setup();
    let asked = 0;
    const server = installFakeApi(
      routes(EDITOR, {
        "POST /job-targets/preview": () => ok(asked++ === 0 ? COUNTS : { ...COUNTS, willRun: 4, summary: "6 devices: 4 will run it." }),
        "POST /registry/bulk-change": fail(409, "selection_changed", "The selection now resolves to 4 devices, not 3."),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await user.click(await screen.findByRole("button", { name: "Change on many devices…" }));
    const dialog = await screen.findByRole("dialog", { name: "Change the registry on many devices" });
    await within(dialog).findByText(COUNTS.summary);
    await user.selectOptions(within(dialog).getByLabelText("What to do"), "create_key");
    await user.type(within(dialog).getByLabelText("Key"), "SOFTWARE\\New");
    await user.type(within(dialog).getByLabelText(/Type 3, the number of devices/), "3");
    await user.click(within(dialog).getByRole("button", { name: "Change 3 devices" }));
    expect(await within(dialog).findByText(/now resolves to 4 devices/)).toBeInTheDocument();
    await within(dialog).findByText("6 devices: 4 will run it.");
    expect(within(dialog).getByLabelText(/Type 4, the number of devices/)).toHaveValue("");
    expect(server.callsTo("POST /job-targets/preview")).toHaveLength(2);
  });

  it("lists each device: the left-out ones with why, then those that will run it", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, {
        "POST /job-targets/preview": ok({
          ...COUNTS,
          devices: [
            { id: "d1", name: "PC-12", site: "Head office", willRun: true },
            { id: "d3", name: "PC-14", site: "Head office", willRun: false, reason: "no_agent", why: "has no agent" },
            { id: "d2", name: "PC-13", site: "Head office", willRun: true },
          ],
        }),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await user.click(await screen.findByRole("button", { name: "Change on many devices…" }));
    const dialog = await screen.findByRole("dialog", { name: "Change the registry on many devices" });
    await within(dialog).findByText(COUNTS.summary);
    await user.click(within(dialog).getByText(/Devices one by one \(2 will run it, 1 left out\)/));
    const rows = within(within(dialog).getByRole("list", { name: "Devices in the selection" })).getAllByRole("listitem");
    expect(rows.map((r) => r.textContent)).toEqual(["PC-14Head officeLeft out: has no agent", "PC-12Head officeWill run it", "PC-13Head officeWill run it", "2 more devices not listed. The counts above include them."]);
  });

  it("is not offered without registry.edit", async () => {
    installFakeApi(routes(VIEWER));
    renderApp("/devices/d1?tab=registry");
    await screen.findByLabelText("Address");
    expect(screen.queryByRole("button", { name: "Change on many devices…" })).not.toBeInTheDocument();
  });

  it("runs on the devices chosen in the list, by their ids", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(EDITOR, {
        "GET /devices": ok({ items: [PC, PC2] }),
        "POST /registry/bulk-change": ok({ jobId: "j8", runs: [], devices: 2, items: 1, protected: false, expiresAt: "2026-12-03T11:00:00Z" }),
      }),
    );
    renderApp("/devices");
    const table = await screen.findByRole("table");
    await user.click(within(table).getByRole("checkbox", { name: "Choose every device in the list" }));
    await user.click(screen.getByRole("button", { name: "Change registry on 2 devices" }));
    const dialog = await screen.findByRole("dialog", { name: "Change the registry on many devices" });
    expect(within(dialog).getByText("2 chosen devices")).toBeInTheDocument();
    expect(server.callsTo("POST /job-targets/preview")).toHaveLength(0);
    await user.selectOptions(within(dialog).getByLabelText("What to do"), "create_key");
    await user.type(within(dialog).getByLabelText("Key"), "SOFTWARE\\New");
    await user.type(within(dialog).getByLabelText(/Type 2, the number of devices/), "2");
    await user.click(within(dialog).getByRole("button", { name: "Change 2 devices" }));
    await waitFor(() => expect(server.call("POST /registry/bulk-change").body).toEqual({
      deviceIds: ["d1", "d2"], hive: "HKLM", view: "64", confirmCount: 2, items: [{ action: "create_key", path: ["SOFTWARE", "New"] }],
    }));
  });
});

describe("a .reg file on many devices", () => {
  const SUMMARY = { hive: "HKLM", bytes: 120, operations: 7, keysEnsured: 3, keysDeleted: 1, valuesSet: 2, valuesDeleted: 1, protected: [] };

  it("reads the file on the server, shows what it does, and sends it with the number typed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(EDITOR, {
        "POST /job-targets/preview": (r: { body: { file?: string } }) => (r.body.file ? ok({ ...COUNTS, import: SUMMARY }) : ok(COUNTS)),
        "POST /registry/bulk-change": ok({ jobId: "j9", runs: [], devices: 3, items: 7, protected: false, expiresAt: "2026-12-03T11:00:00Z" }),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await user.click(await screen.findByRole("button", { name: "Change on many devices…" }));
    const dialog = await screen.findByRole("dialog", { name: "Change the registry on many devices" });
    await within(dialog).findByText(COUNTS.summary);
    await user.selectOptions(within(dialog).getByLabelText("What to do"), "import");
    const text = "Windows Registry Editor Version 5.00\n\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\Vendor\\App]\n";
    await user.upload(within(dialog).getByLabelText(".reg file"), new File([text], "app.reg", { type: "text/plain" }));
    expect(await within(dialog).findByText(/app\.reg: 7 operations/)).toBeInTheDocument();
    expect(within(dialog).getByText(/3 keys made if missing, 1 deleted, 2 values set, 1 deleted/)).toBeInTheDocument();
    await user.type(within(dialog).getByLabelText(/Type 3, the number of devices/), "3");
    await user.click(within(dialog).getByRole("button", { name: "Change 3 devices" }));
    await waitFor(() => expect(server.call("POST /registry/bulk-change").body).toMatchObject({ selection: { kind: "site", id: "s1" }, view: "64", confirmCount: 3, file: btoa(text) }));
    expect((server.call("POST /registry/bulk-change").body as Record<string, unknown>).items).toBeUndefined();
    await within(dialog).findByText("Started on 3 devices");
  });

  it("does not run a file the server refuses", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, {
        "POST /job-targets/preview": (r: { body: { file?: string } }) => (r.body.file ? fail(422, "validation_failed", "Invalid.", { file: "The file names a key EasyRMM refuses: SAM." }) : ok(COUNTS)),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await user.click(await screen.findByRole("button", { name: "Change on many devices…" }));
    const dialog = await screen.findByRole("dialog", { name: "Change the registry on many devices" });
    await within(dialog).findByText(COUNTS.summary);
    await user.selectOptions(within(dialog).getByLabelText("What to do"), "import");
    await user.upload(within(dialog).getByLabelText(".reg file"), new File(["x"], "bad.reg"));
    expect(await within(dialog).findByText(/refuses: SAM/)).toBeInTheDocument();
    // Nothing can be confirmed for it.
    expect(within(dialog).getByLabelText(/the number of devices/)).toBeDisabled();
    expect(within(dialog).getByRole("button", { name: /^Change \d+ devices?$/ })).toBeDisabled();
  });
});

describe("the bulk change by tag", () => {
  it("counts and changes the devices of the organization that carry a typed tag", async () => {
    const user = userEvent.setup();
    const tagged: TargetCounts = { ...COUNTS, kind: "tag", id: "o1", tag: "kiosk", label: "Tag kiosk in Northwind Traders", selected: 2, willRun: 2, leftOut: [], summary: "2 devices: all will run it." };
    const server = installFakeApi(
      routes(EDITOR, {
        "POST /job-targets/preview": (req: { body?: { selection?: { kind: string } } }) => ({ status: 200, body: req.body?.selection?.kind === "tag" ? tagged : COUNTS }),
        "POST /registry/bulk-change": ok({ jobId: "j8", runs: [], devices: 2, items: 1, protected: false, expiresAt: "2026-12-03T11:00:00Z" }),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await user.type(await screen.findByLabelText("Address"), "HKLM\\SOFTWARE\\Vendor{enter}");
    await screen.findByText("Count");
    await user.click(screen.getByRole("button", { name: "Change on many devices…" }));
    const dialog = await screen.findByRole("dialog", { name: "Change the registry on many devices" });
    await user.type(within(dialog).getByLabelText("Or the devices with a tag"), "kiosk");
    await within(dialog).findByText(tagged.summary);
    await user.type(within(dialog).getByLabelText("Value name"), "Level");
    await user.selectOptions(within(dialog).getByLabelText("Type"), "4");
    await user.clear(within(dialog).getByLabelText("Data"));
    await user.type(within(dialog).getByLabelText("Data"), "5");
    await user.type(within(dialog).getByLabelText(/Type 2, the number of devices/), "2");
    await user.click(within(dialog).getByRole("button", { name: "Change 2 devices" }));
    await waitFor(() => expect(server.call("POST /registry/bulk-change").body).toMatchObject({ selection: { kind: "tag", id: "o1", tag: "kiosk" }, confirmCount: 2 }));
  });
});

describe("the tree's menu", () => {
  it("offers Change registry on an organization, a site and a group, and opens the dialog with it", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(EDITOR),
      "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
      "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
      "GET /device-tree": ok({ groups: [], counts: [{ siteId: "s1", groupId: null, total: 1, online: 1 }] }),
      "GET /devices": ok({ items: [PC] }),
      "GET /scripts": ok({ items: [] }),
      "GET /jobs": ok({ items: [] }),
      "GET /audit": ok({ items: [] }),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices");
    const tree = await screen.findByRole("tree");
    const row = await within(tree).findByRole("treeitem", { name: /^Head office/ });
    act(() => row.focus());
    fireEvent.keyDown(row, { key: "F10", shiftKey: true });
    await user.click(within(await screen.findByRole("menu", { name: "Actions for Head office" })).getByRole("menuitem", { name: "Change registry…" }));
    const dialog = await screen.findByRole("dialog", { name: "Change the registry on many devices" });
    await within(dialog).findByText(COUNTS.summary);
    expect(server.call("POST /job-targets/preview").body).toEqual({ selection: { kind: "site", id: "s1" }, purpose: "registry" });
  });
});

describe("the tree's Run script on a site", () => {
  it("picks a script, shows the counts and the devices, and runs it with the selection and the number typed", async () => {
    const user = userEvent.setup();
    const scripts = ok({ items: [script("sc1", "Disk report")] });
    const server = installFakeApi({
      ...routes(sessionView({ isSuperAdmin: false, permissions: [...VIEW, "script.run"] }), {
        "GET /scripts": scripts,
        "GET /scripts/:id": ok(script("sc1", "Disk report")),
        "POST /job-targets/preview": ok({ ...COUNTS, devices: [{ id: "d1", name: "PC-12", site: "Head office", willRun: true }] }),
        "POST /jobs": ok(job("j9", "Disk report")),
        "GET /jobs/:id": ok(job("j9", "Disk report")),
      }),
      "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
      "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
      "GET /device-tree": ok({ groups: [], counts: [{ siteId: "s1", groupId: null, total: 1, online: 1 }] }),
      "GET /devices": ok({ items: [PC] }),
      "GET /jobs": ok({ items: [] }),
      "GET /audit": ok({ items: [] }),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices");
    const tree = await screen.findByRole("tree");
    const row = await within(tree).findByRole("treeitem", { name: /^Head office/ });
    act(() => row.focus());
    fireEvent.keyDown(row, { key: "F10", shiftKey: true });
    const menu = await screen.findByRole("menu", { name: "Actions for Head office" });
    // Without registry.edit the registry entry is not there; the script one is.
    expect(within(menu).queryByRole("menuitem", { name: "Change registry…" })).toBeNull();
    await user.click(within(menu).getByRole("menuitem", { name: "Run script…" }));
    const dialog = await screen.findByRole("dialog", { name: "Run a script" });
    await user.selectOptions(await within(dialog).findByLabelText(/^Script/), "sc1");
    await within(dialog).findByText(COUNTS.summary);
    expect(server.call("POST /job-targets/preview").body).toEqual({ selection: { kind: "site", id: "s1" }, purpose: "script", scriptId: "sc1" });
    expect(within(dialog).getByText("Devices one by one", { exact: false })).toBeInTheDocument();

    // The number typed must be the number that will run it.
    await user.type(within(dialog).getByLabelText(/Type 3, the number of devices/), "5");
    await user.click(within(dialog).getByRole("button", { name: "Run on 3 devices" }));
    expect(await within(dialog).findByText("Type 3, the number of devices that will run it.")).toBeInTheDocument();
    expect(server.callsTo("POST /jobs")).toHaveLength(0);
    await user.clear(within(dialog).getByLabelText(/Type 3, the number of devices/));
    await user.type(within(dialog).getByLabelText(/Type 3, the number of devices/), "3");
    await user.click(within(dialog).getByRole("button", { name: "Run on 3 devices" }));
    await waitFor(() => expect(server.callsTo("POST /jobs")).toHaveLength(1));
    expect(server.call("POST /jobs").body).toMatchObject({ scriptId: "sc1", deviceIds: [], selection: { kind: "site", id: "s1" }, confirmCount: 3 });
  });

  it("is not offered without script.run", async () => {
    installFakeApi({
      ...routes(VIEWER),
      "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
      "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
      "GET /device-tree": ok({ groups: [], counts: [{ siteId: "s1", groupId: null, total: 1, online: 1 }] }),
      "GET /devices": ok({ items: [PC] }),
      "GET /jobs": ok({ items: [] }),
      "GET /audit": ok({ items: [] }),
      "GET /scripts": ok({ items: [] }),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices");
    const row = await within(await screen.findByRole("tree")).findByRole("treeitem", { name: /^Head office/ });
    act(() => row.focus());
    fireEvent.keyDown(row, { key: "F10", shiftKey: true });
    // No entry at all, so no menu opens.
    expect(screen.queryByRole("menuitem", { name: "Run script…" })).toBeNull();
  });
});

describe("the job's page", () => {
  const CHANGE = job("j7", "Registry change", {
    kind: "registry_change", scriptId: null, shell: "none" as never, total: 3, finished: true, runs: [],
    selection: { kind: "site", id: "s1", label: "Site Head office", counts: COUNTS },
  });

  it("shows what the devices were chosen by and offers Undo on all with the count typed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(EDITOR),
      "GET /jobs/:id": ok(CHANGE),
      "POST /jobs/:id/registry/undo-all": ok({ undone: [], skipped: [] }),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/jobs/j7");
    expect(await screen.findByText("Site Head office")).toBeInTheDocument();
    expect(screen.getByText(COUNTS.summary)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Undo on all" }));
    const undo = await screen.findByRole("dialog", { name: "Undo on all devices" });
    await user.click(within(undo).getByLabelText(/Undo anyway/));
    await user.type(within(undo).getByLabelText(/Type 3, the number of devices/), "3");
    await user.click(within(undo).getByRole("button", { name: "Undo on all" }));
    await waitFor(() => expect(server.call("POST /jobs/:id/registry/undo-all").body).toEqual({ confirmCount: 3, anyway: true }));
  });

  it("has no Undo on all without registry.edit", async () => {
    installFakeApi({ ...routes(VIEWER), "GET /jobs/:id": ok(CHANGE) } as Parameters<typeof installFakeApi>[0]);
    renderApp("/jobs/j7");
    await screen.findByText("Site Head office");
    expect(screen.queryByRole("button", { name: "Undo on all" })).not.toBeInTheDocument();
  });
});
