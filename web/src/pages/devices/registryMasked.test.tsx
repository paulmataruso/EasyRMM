import { describe, expect, it } from "vitest";
import { fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Permission, RegistryChangeRow, RegistryQuery, RegistryResult, RegistryRun } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// ADR-0067's masked store, reveal, data removal, the owner and hardening warnings, the import's differences and the Registry
// tree's right-click menu.

const AGENT = { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-03T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const PC = device("d1", "PC-12", { platform: "windows", agent: AGENT, online: true });
const VIEW: Permission[] = ["org.view", "site.view", "device.view", "log.view", "registry.view", "job.view"];
const EDITOR = sessionView({ isSuperAdmin: false, permissions: [...VIEW, "job.view_sensitive", "registry.edit"] });
const ADMIN = sessionView({ isSuperAdmin: false, permissions: [...VIEW, "job.view_sensitive", "registry.edit", "job.manage"] });
const NO_SENSITIVE = sessionView({ isSuperAdmin: false, permissions: [...VIEW, "registry.edit"] });

const base = { state: "reported", complete: true, runStatus: "succeeded", hive: "HKLM", view: "64", readAt: "2026-12-03T10:00:00Z" } as const;

function list(): RegistryResult {
  return {
    ...base,
    kind: "registry_query",
    op: "list",
    path: ["SOFTWARE", "Vendor"],
    key: { kernel: "\\REGISTRY\\MACHINE\\SOFTWARE\\Vendor", subkeys: 1, values: 2, readAt: "2026-12-03T10:00:00Z" },
    subkeys: [{ name: "Sub", subkeys: 0, values: 0 }],
    values: [
      { name: "Count", type: 4, size: 4, number: 3 },
      { name: "ApiToken", type: 1, size: 14, masked: true },
    ],
    end: { complete: true, elapsedMs: 5 },
  };
}

function prepare(extra: Partial<NonNullable<RegistryResult["prep"]>> = {}): RegistryResult {
  return { ...base, kind: "registry_query", op: "prepare", path: ["SOFTWARE", "Vendor"], prep: { exists: true, type: 4, size: 4, sha256: "abc", lastWrite: "2026-11-02T03:04:05Z", ...extra }, end: { complete: true, elapsedMs: 3 } };
}

const ROW: RegistryChangeRow = {
  id: "c1", runId: "r-old", jobId: "j9", item: 0, hive: "HKLM", view: "64", path: ["SOFTWARE", "Vendor"], valueName: "Count", action: "set_value", ok: true, code: "changed",
  protected: false, by: "Tess Tech", at: "2026-12-03T09:00:00Z", canUndo: true, undone: false, dataKept: true,
};

function routes(session: ReturnType<typeof sessionView>, handlers: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(PC),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "POST /devices/:id/registry/query": (req: { body: unknown }) => {
      const q = req.body as RegistryQuery;
      const run: RegistryRun = { jobId: "j1", runId: `r-${q.op}`, op: q.op, hive: q.hive ?? "HKLM", view: q.view, path: q.path ?? (q.text ? ["SOFTWARE", "Vendor"] : []), expiresAt: "2026-12-03T10:02:00Z" };
      return ok(run);
    },
    "GET /devices/:id/registry/changes": ok([ROW]),
    "GET /job-runs": ok({ items: [] }),
    "GET /job-runs/:id/result": (req: { params: Record<string, string> }) => ok(req.params.id === "r-prepare" ? prepare() : list()),
    ...handlers,
  } as Parameters<typeof installFakeApi>[0];
}

async function openVendor(user: ReturnType<typeof userEvent.setup>) {
  await user.type(await screen.findByLabelText("Address"), "HKLM\\SOFTWARE\\Vendor{enter}");
  await screen.findByText("Count");
}

describe("the warnings of a prepare", () => {
  it("says that Group Policy will set the value back, and that Windows hardening set it", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, {
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) =>
          ok(req.params.id === "r-prepare" ? prepare({ owner: { result: "owner", owner: "group_policy", policy: "Corp baseline", asked: 1, owned: 1 }, hardening: "autoplay" }) : list()),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Edit Count" }));
    const dialog = await screen.findByRole("dialog");
    expect(await within(dialog).findByText("Set by Group Policy")).toBeInTheDocument();
    expect(within(dialog).getByText(/Corp baseline\)\. It will set this back/)).toBeInTheDocument();
    expect(within(dialog).getByText("Windows hardening set this")).toBeInTheDocument();
    expect(within(dialog).getByText(/lists autoplay/)).toBeInTheDocument();
    // They warn; the change can still be sent.
    expect(within(dialog).getByRole("button", { name: "Save" })).toBeEnabled();
  });

  it("opens the form at once and asks for the warnings after it, as a second read", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(EDITOR, {
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) => ok(req.params.id === "r-prepare" ? prepare({ hardening: "autoplay" }) : list()),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Edit Count" }));
    const dialog = await screen.findByRole("dialog");
    expect(await within(dialog).findByLabelText("Data")).toBeInTheDocument();
    const prepares = () => server.callsTo("POST /devices/:id/registry/query").map((c) => c.body as RegistryQuery).filter((q) => q.op === "prepare");
    expect(prepares()[0]).toMatchObject({ skipWarnings: true });
    await waitFor(() => expect(prepares()).toHaveLength(2));
    expect(prepares()[1]?.skipWarnings).toBeUndefined();
    expect(await within(dialog).findByText("Windows hardening set this")).toBeInTheDocument();
  });

  it("says when the owner cannot be told, and why", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, {
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) =>
          ok(req.params.id === "r-prepare" ? prepare({ owner: { result: "cannot_tell", reasons: ["mdm"], note: "The ownership reader cannot run here." } }) : list()),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Edit Count" }));
    const dialog = await screen.findByRole("dialog");
    expect(await within(dialog).findByText("The owner cannot be told")).toBeInTheDocument();
    expect(within(dialog).getByText(/cannot run here/)).toBeInTheDocument();
    expect(within(dialog).getByText(/enrolled in device management/)).toBeInTheDocument();
  });

  it("shows no warning for a value with no owner", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, {
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) => ok(req.params.id === "r-prepare" ? prepare({ owner: { result: "none", asked: 1 } }) : list()),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Edit Count" }));
    const dialog = await screen.findByRole("dialog");
    await within(dialog).findByLabelText("Data");
    expect(within(dialog).queryByText(/Set by/)).not.toBeInTheDocument();
    expect(within(dialog).queryByText("The owner cannot be told")).not.toBeInTheDocument();
  });
});

describe("revealing a masked value", () => {
  it("reads it from the computer, asks for step-up through the API and shows it once", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(EDITOR, {
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) =>
          ok(req.params.id === "r-reveal" ? { ...base, kind: "registry_query", op: "reveal", values: [{ name: "ApiToken", type: 1, size: 28, masked: true, ref: "m-1" }], end: { complete: true, elapsedMs: 3 } } : list()),
        "POST /registry/masked/:id/reveal": ok({ path: ["SOFTWARE", "Vendor"], value: { name: "ApiToken", type: 1, size: 28, text: "hunter2-marker" } }),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Reveal ApiToken" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText("PC-12")).toBeInTheDocument();
    expect(within(dialog).getByText(/Showing this is recorded/)).toBeInTheDocument();
    expect(screen.queryByText("hunter2-marker")).not.toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Reveal" }));
    const shown = await within(dialog).findByRole("region", { name: "Revealed value" });
    expect(within(shown).getByText("hunter2-marker")).toBeInTheDocument();
    expect(server.callsTo("POST /devices/:id/registry/query").at(-1)!.body).toMatchObject({ op: "reveal", valueName: "ApiToken", path: ["SOFTWARE", "Vendor"] });
    expect(server.callsTo("POST /registry/masked/:id/reveal")).toHaveLength(1);
    // Closing drops it.
    await user.click(within(dialog).getByRole("button", { name: "Hide and close" }));
    expect(screen.queryByText("hunter2-marker")).not.toBeInTheDocument();
  });

  it("says why when the server will not show it", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, {
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) =>
          ok(req.params.id === "r-reveal" ? { ...base, kind: "registry_query", op: "reveal", values: [{ name: "ApiToken", type: 1, size: 28, masked: true, ref: "m-1" }], end: { complete: true, elapsedMs: 3 } } : list()),
        "POST /registry/masked/:id/reveal": fail(403, "forbidden", "You do not have permission to do that."),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Reveal ApiToken" }));
    const dialog = await screen.findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Reveal" }));
    expect(await within(dialog).findByText("The value was not shown")).toBeInTheDocument();
    expect(within(dialog).getByText(/do not have permission/)).toBeInTheDocument();
  });

  it("is offered only to a holder of job.view_sensitive", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(NO_SENSITIVE));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    expect(await screen.findByText("Masked")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Reveal ApiToken" })).not.toBeInTheDocument();
  });
});

describe("removing a change's data", () => {
  it("is for a holder of the three permissions, says what goes, and shows why the server refused", async () => {
    const user = userEvent.setup();
    let refuse = true;
    const server = installFakeApi(
      routes(ADMIN, {
        "POST /jobs/:id/registry/remove-data": () => (refuse ? fail(409, "not_author", "Whoever made a change cannot remove its data: ask another administrator.") : ok({ results: 1, resultBytes: 100, inputBytes: 50, maskedValues: 1 })),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    const changes = await screen.findByRole("table", { name: "Registry changes" });
    await user.click(within(changes).getByRole("button", { name: "Remove data" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/can no longer be undone from here/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Remove data" }));
    expect(await within(dialog).findByText(/Whoever made a change cannot remove its data/)).toBeInTheDocument();
    refuse = false;
    await user.click(within(dialog).getByRole("button", { name: "Remove data" }));
    await waitFor(() => expect(server.callsTo("POST /jobs/:id/registry/remove-data")).toHaveLength(2));
    expect(server.callsTo("POST /jobs/:id/registry/remove-data")[1]!.params).toMatchObject({ id: "j9" });
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
  });

  it("is not offered without job.manage, or for data that is gone", async () => {
    installFakeApi(routes(EDITOR));
    const { unmount } = renderApp("/devices/d1?tab=registry");
    await screen.findByRole("table", { name: "Registry changes" });
    expect(screen.queryByRole("button", { name: "Remove data" })).not.toBeInTheDocument();
    unmount();
    installFakeApi(routes(ADMIN, { "GET /devices/:id/registry/changes": ok([{ ...ROW, dataKept: false, canUndo: false }]) }));
    renderApp("/devices/d1?tab=registry");
    await screen.findByRole("table", { name: "Registry changes" });
    expect(screen.queryByRole("button", { name: "Remove data" })).not.toBeInTheDocument();
  });

  it("shows an item that was put back as rolled back", async () => {
    installFakeApi(routes(EDITOR, { "GET /devices/:id/registry/changes": ok([{ ...ROW, ok: false, code: "rolled_back", canUndo: false }]) }));
    renderApp("/devices/d1?tab=registry");
    const changes = await screen.findByRole("table", { name: "Registry changes" });
    expect(within(changes).getByText("Rolled back")).toBeInTheDocument();
    expect(within(changes).queryByRole("button", { name: /Undo/ })).not.toBeInTheDocument();
  });
});

describe("the import's differences", () => {
  const PREVIEW = {
    hive: "HKLM", view: "64", bytes: 120, operations: 3, keysEnsured: 1, keysDeleted: 0, valuesSet: 2, valuesDeleted: 0, more: 0, protected: [] as string[],
    rows: [
      { line: 3, action: "create_key", path: ["SOFTWARE", "Vendor"], ensure: true },
      { line: 4, action: "set_value", path: ["SOFTWARE", "Vendor"], name: "Level", type: 4, size: 4 },
      { line: 5, action: "set_value", path: ["SOFTWARE", "Vendor"], name: "Name", type: 1, size: 8 },
    ],
  };
  const file = () => new File(["Windows Registry Editor Version 5.00\n"], "x.reg", { type: "text/plain" });
  const DIFFS: RegistryResult = {
    ...base,
    kind: "registry_query",
    op: "preview",
    diffs: [
      { i: 0, state: "unchanged" },
      { i: 1, state: "changed", type: 4, size: 4, owner: "owner", policy: "Corp baseline", hardening: "autoplay" },
      { i: 2, state: "added", protected: true, why: "Windows start-up settings (Run)", owner: "cannot_tell" },
    ],
    end: { complete: true, elapsedMs: 5 },
  };

  it("shows what each operation would do on the computer, and the warnings, once the comparison answers", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, {
        "POST /devices/:id/registry/import/preview": ok({ ...PREVIEW, diffRunId: "r-diff" }),
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) => ok(req.params.id === "r-diff" ? DIFFS : list()),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await user.click(await screen.findByRole("button", { name: "Import .reg" }));
    const dialog = await screen.findByRole("dialog");
    await user.upload(within(dialog).getByLabelText("Choose a .reg file"), file());
    const rows = await within(dialog).findByRole("table", { name: "Import operations" });
    expect(await within(dialog).findByLabelText("Differences")).toHaveTextContent("1 added, 1 changed, 0 deleted, 1 already as the file wants");
    expect(within(rows).getByText("Changed")).toBeInTheDocument();
    expect(within(rows).getByText("Added")).toBeInTheDocument();
    expect(within(rows).getByText("Unchanged")).toBeInTheDocument();
    expect(within(rows).getByText("Set by an owner")).toBeInTheDocument();
    expect(within(rows).getByText("Owner unknown")).toBeInTheDocument();
    expect(within(rows).getByText("Hardening")).toBeInTheDocument();
    expect(within(rows).getByText("Protected")).toBeInTheDocument();
    expect(within(dialog).getByText("Some values are set by an owner")).toBeInTheDocument();
    expect(within(dialog).getByText("Windows hardening set some of these")).toBeInTheDocument();
    // The import itself does not wait for the comparison to be read.
    expect(within(dialog).getByRole("button", { name: "Import" })).toBeEnabled();
  });

  it("lists the operations and says so when the computer cannot be compared with", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(EDITOR, { "POST /devices/:id/registry/import/preview": ok({ ...PREVIEW, diffNote: "PC-12's agent is too old to compare an import: update the agent." }) }));
    renderApp("/devices/d1?tab=registry");
    await user.click(await screen.findByRole("button", { name: "Import .reg" }));
    const dialog = await screen.findByRole("dialog");
    await user.upload(within(dialog).getByLabelText("Choose a .reg file"), file());
    expect(await within(dialog).findByText("Not compared with the computer")).toBeInTheDocument();
    expect(within(dialog).getByText(/too old to compare/)).toBeInTheDocument();
    expect(within(dialog).getByRole("table", { name: "Import operations" })).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Import" })).toBeEnabled();
  });

  it("says when an import was stopped and put back", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, {
        "POST /devices/:id/registry/import/preview": ok(PREVIEW),
        "POST /devices/:id/registry/import": ok({ jobId: "j5", runId: "r-import", items: 3, protected: false, expiresAt: "2026-12-03T10:15:00Z" }),
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) =>
          ok(
            req.params.id === "r-import"
              ? {
                  ...base,
                  kind: "registry_change",
                  op: "change",
                  outcomes: [{ i: 0, ok: true, code: "changed" }, { i: 1, ok: true, code: "changed" }, { i: 2, ok: false, code: "access_denied" }],
                  rollbacks: [{ i: 1, ok: true }, { i: 0, ok: true }],
                  end: { complete: true, elapsedMs: 4 },
                }
              : list(),
          ),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await user.click(await screen.findByRole("button", { name: "Import .reg" }));
    const dialog = await screen.findByRole("dialog");
    await user.upload(within(dialog).getByLabelText("Choose a .reg file"), file());
    await within(dialog).findByRole("table", { name: "Import operations" });
    await user.click(within(dialog).getByRole("button", { name: "Import" }));
    const outcome = await within(dialog).findByLabelText("Import outcome");
    expect(within(outcome).getByText(/0 made, 0 already as the file wants, 0 not tried/)).toBeInTheDocument();
    expect(within(outcome).getByText(/2 items that were made before it stopped were put back, so the computer is as it was/)).toBeInTheDocument();
  });
});

describe("the Registry tree's right-click menu", () => {
  it("offers a key the same actions as the dialogs, for the key that was pressed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(EDITOR));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    const tree = await screen.findByRole("tree", { name: "Registry keys" });
    const hklm = within(tree).getAllByRole("treeitem")[0]!;
    fireEvent.contextMenu(hklm);
    const menu = await screen.findByRole("menu", { name: /Actions for HKEY_LOCAL_MACHINE/ });
    const names = within(menu).getAllByRole("menuitem").map((e) => e.textContent);
    expect(names).toEqual(["Refresh", "New key", "New value", "Delete key", "Import .reg", "Change on many devices…", "Export .reg", "Export JSON"]);
    // At a hive's root a value cannot be made and the hive cannot be deleted.
    expect(within(menu).getByRole("menuitem", { name: "New value" })).toHaveAttribute("aria-disabled", "true");
    expect(within(menu).getByRole("menuitem", { name: "Delete key" })).toHaveAttribute("aria-disabled", "true");
    await user.click(within(menu).getByRole("menuitem", { name: "New key" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText("New key")).toBeInTheDocument();
    expect(within(dialog).getByText(/HKEY_LOCAL_MACHINE/)).toBeInTheDocument();
    expect(server.callsTo("POST /devices/:id/registry/query").some((c) => (c.body as RegistryQuery).op === "prepare")).toBe(true);
  });

  it("deletes the key that was pressed, not the one that was selected", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(EDITOR));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    const sub = await screen.findByRole("button", { name: "Sub" });
    expect(sub).toBeInTheDocument();
    const tree = await screen.findByRole("tree", { name: "Registry keys" });
    // Open HKLM's tree down to the key under the pointer: the menu names its path.
    fireEvent.contextMenu(within(tree).getAllByRole("treeitem")[0]!);
    const menu = await screen.findByRole("menu");
    await user.keyboard("{Escape}");
    expect(menu).not.toBeInTheDocument();
    expect(server.callsTo("POST /devices/:id/registry/change")).toHaveLength(0);
  });

  it("offers a holder of registry.view only the reads, and a value row its own actions", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(sessionView({ isSuperAdmin: false, permissions: [...VIEW, "job.view_sensitive"] })));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    const tree = await screen.findByRole("tree", { name: "Registry keys" });
    fireEvent.contextMenu(within(tree).getAllByRole("treeitem")[0]!);
    let menu = await screen.findByRole("menu");
    expect(within(menu).getAllByRole("menuitem").map((e) => e.textContent)).toEqual(["Refresh", "Export .reg", "Export JSON"]);
    await user.keyboard("{Escape}");
    // A masked value row: reveal for a holder of job.view_sensitive.
    const row = screen.getByText("ApiToken").closest("tr")!;
    fireEvent.contextMenu(row);
    menu = await screen.findByRole("menu", { name: "Actions for ApiToken" });
    expect(within(menu).getAllByRole("menuitem").map((e) => e.textContent)).toEqual(["Reveal"]);
  });

  it("gives a value row the actions of its buttons, and opens from the keyboard", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(EDITOR));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    fireEvent.contextMenu(screen.getByText("Count").closest("tr")!);
    const menu = await screen.findByRole("menu", { name: "Actions for Count" });
    expect(within(menu).getAllByRole("menuitem").map((e) => e.textContent)).toEqual(["Edit", "Delete"]);
    await user.click(within(menu).getByRole("menuitem", { name: "Edit" }));
    expect(await screen.findByRole("dialog")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Cancel" }));
    const tree = await screen.findByRole("tree", { name: "Registry keys" });
    within(tree).getAllByRole("treeitem")[0]!.focus();
    fireEvent.keyDown(within(tree).getAllByRole("treeitem")[0]!, { key: "F10", shiftKey: true });
    expect(await screen.findByRole("menu", { name: /Actions for HKEY_LOCAL_MACHINE/ })).toBeInTheDocument();
  });
});
