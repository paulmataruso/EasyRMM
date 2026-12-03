import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Permission, RegistryChangeRequest, RegistryChangeRow, RegistryQuery, RegistryResult, RegistryRun } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { EMPTY_FORM, formOf, outcomeText, rawValue, valueOfForm } from "./registry/registryEdit";

const AGENT = { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-03T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const PC = device("d1", "PC-12", { platform: "windows", agent: AGENT, online: true });
const PERMS: Permission[] = ["org.view", "site.view", "device.view", "log.view", "registry.view", "job.view", "job.view_sensitive"];
const EDITOR = sessionView({ isSuperAdmin: false, permissions: [...PERMS, "registry.edit"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: PERMS });

const base = { state: "reported", complete: true, runStatus: "succeeded", hive: "HKLM", view: "64", readAt: "2026-12-03T10:00:00Z" } as const;

function list(): RegistryResult {
  return {
    ...base,
    kind: "registry_query",
    op: "list",
    path: ["SOFTWARE", "Vendor"],
    key: { kernel: "\\REGISTRY\\MACHINE\\SOFTWARE\\Vendor", subkeys: 0, values: 2, readAt: "2026-12-03T10:00:00Z" },
    subkeys: [],
    values: [
      { name: "Count", type: 4, size: 4, number: 3 },
      { name: "Odd", type: 0, size: 2, base64: "AQI=" },
    ],
    end: { complete: true, elapsedMs: 5 },
  };
}

function prepare(extra: Partial<NonNullable<RegistryResult["prep"]>> = {}): RegistryResult {
  return { ...base, kind: "registry_query", op: "prepare", path: ["SOFTWARE", "Vendor"], prep: { exists: true, type: 4, size: 4, sha256: "abc", lastWrite: "2026-11-02T03:04:05Z", ...extra }, end: { complete: true, elapsedMs: 3 } };
}

function changed(name: string): RegistryResult {
  return {
    ...base,
    kind: "registry_change",
    op: "change",
    path: [],
    backups: [{ i: 0, action: "set_value", path: ["SOFTWARE", "Vendor"], name, existed: true, type: 4, size: 4, data: "AwAAAA==" }],
    outcomes: [{ i: 0, ok: true, code: "changed", after: { existed: true, type: 4, size: 4, data: "BQAAAA==" } }],
    end: { complete: true, elapsedMs: 4 },
  };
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
    "POST /devices/:id/registry/change": ok({ jobId: "j2", runId: "r-change", items: 1, protected: false, expiresAt: "2026-12-03T10:15:00Z" }),
    "GET /job-runs": ok({ items: [] }),
    "GET /job-runs/:id/result": (req: { params: Record<string, string> }) => ok(req.params.id === "r-prepare" ? prepare() : req.params.id === "r-change" ? changed("Count") : list()),
    ...handlers,
  } as Parameters<typeof installFakeApi>[0];
}

async function openVendor(user: ReturnType<typeof userEvent.setup>) {
  await user.type(await screen.findByLabelText("Address"), "HKLM\\SOFTWARE\\Vendor{enter}");
  await screen.findByText("Count");
}

describe("the value form", () => {
  it("turns each type's input into the value the server takes, and says what is wrong in plain words", () => {
    expect(valueOfForm({ ...EMPTY_FORM, type: 1, text: "hello" })).toEqual({ value: { text: "hello" } });
    expect(valueOfForm({ ...EMPTY_FORM, type: 1, text: "a\u0000b" })).toHaveProperty("error");
    expect(valueOfForm({ ...EMPTY_FORM, type: 7, items: "a\nb" })).toEqual({ value: { items: ["a", "b"] } });
    expect(valueOfForm({ ...EMPTY_FORM, type: 7, items: "" })).toEqual({ value: { items: [] } });
    expect(valueOfForm({ ...EMPTY_FORM, type: 7, items: "a\n\nb" })).toEqual({ error: "A list cannot have an empty line." });
    expect(valueOfForm({ ...EMPTY_FORM, type: 4, number: "0x1F" })).toEqual({ value: { number: 31 } });
    expect(valueOfForm({ ...EMPTY_FORM, type: 4, number: "4294967295" })).toEqual({ value: { number: 4294967295 } });
    expect(valueOfForm({ ...EMPTY_FORM, type: 4, number: "4294967296" })).toHaveProperty("error");
    expect(valueOfForm({ ...EMPTY_FORM, type: 4, number: "-1" })).toHaveProperty("error");
    expect(valueOfForm({ ...EMPTY_FORM, type: 11, number: "18446744073709551615" })).toEqual({ value: { decimal: "18446744073709551615" } });
    expect(valueOfForm({ ...EMPTY_FORM, type: 11, number: "18446744073709551616" })).toHaveProperty("error");
    expect(valueOfForm({ ...EMPTY_FORM, type: 3, hex: "0A ff 10" })).toEqual({ value: { base64: btoa("\n\xff\x10") } });
    expect(valueOfForm({ ...EMPTY_FORM, type: 3, hex: "0A F" })).toHaveProperty("error");
    expect(valueOfForm({ ...EMPTY_FORM, type: 3, hex: "" })).toEqual({ value: { base64: "" } });
    expect(valueOfForm({ ...EMPTY_FORM, type: 6 })).toHaveProperty("error");
  });

  it("starts from an existing value, and reads before and after data of every type", () => {
    expect(formOf({ name: "x", type: 7, size: 6, items: ["a", "b"] })).toMatchObject({ type: 7, items: "a\nb" });
    expect(formOf({ name: "x", type: 11, size: 8, decimal: "99" })).toMatchObject({ number: "99" });
    expect(formOf({ name: "x", type: 3, size: 2, base64: "AQI=" })).toMatchObject({ hex: "01 02" });
    expect(rawValue("x", 1, "aABpAAAA", 6, false)).toMatchObject({ text: "hi" });
    expect(rawValue("x", 7, "YQAAAGIAAAAAAA==", 10, false)).toMatchObject({ items: ["a", "b"] });
    expect(rawValue("x", 4, "BQAAAA==", 4, false)).toMatchObject({ number: 5 });
    expect(rawValue("x", 11, "AQAAAAAAAAA=", 8, false)).toMatchObject({ decimal: "1" });
    expect(rawValue("x", 3, "AQI=", 2, false)).toMatchObject({ base64: "AQI=" });
    expect(rawValue("x", 1, "ignored", 6, true)).toMatchObject({ masked: true });
    expect(outcomeText({ code: "changed_since" })).toMatch(/changed since you looked/);
    expect(outcomeText({ code: "protected" })).toMatch(/protected/);
    expect(outcomeText({ code: "x", message: "Said by the agent." })).toBe("Said by the agent.");
  });
});

describe("editing the registry", () => {
  it("shows no editing to a holder of registry.view only", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(VIEWER));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    expect(screen.queryByRole("button", { name: "New key" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /^Edit Count/ })).not.toBeInTheDocument();
    // The list of changes is for them to read, without undo.
    const changes = await screen.findByRole("table", { name: "Registry changes" });
    expect(within(changes).getByText("Tess Tech")).toBeInTheDocument();
    expect(within(changes).queryByRole("button", { name: /Undo/ })).not.toBeInTheDocument();
  });

  it("reads what is there, names the device, and sends a checked change", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(EDITOR));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Edit Count" }));
    const dialog = await screen.findByRole("dialog");
    expect(server.callsTo("POST /devices/:id/registry/query").at(-1)!.body).toMatchObject({ op: "prepare", valueName: "Count", path: ["SOFTWARE", "Vendor"] });
    expect(within(dialog).getByText("PC-12")).toBeInTheDocument();
    const data = await within(dialog).findByLabelText("Data");
    await user.clear(data);
    await user.type(data, "5");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    // What is sent carries what the person saw, so the agent can tell if it changed since.
    await waitFor(() => expect(server.callsTo("POST /devices/:id/registry/change")).toHaveLength(1));
    const body = server.callsTo("POST /devices/:id/registry/change")[0]!.body as RegistryChangeRequest;
    expect(body).toMatchObject({ hive: "HKLM", view: "64", items: [{ action: "set_value", path: ["SOFTWARE", "Vendor"], name: "Count", type: 4, value: { number: 5 }, expect: { type: 4, sha256: "abc" } }] });
    expect(body.confirmName).toBeUndefined();
    // The outcome shows the value before and after.
    const outcome = await within(dialog).findByLabelText("Outcome");
    expect(within(outcome).getByText("Done")).toBeInTheDocument();
    expect(within(outcome).getByText(/Before: REG_DWORD, 0x00000003 \(3\)/)).toBeInTheDocument();
    expect(within(outcome).getByText(/After: REG_DWORD, 0x00000005 \(5\)/)).toBeInTheDocument();
  });

  it("does not edit a value of a type it does not write", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(EDITOR));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    expect(await screen.findByRole("button", { name: "Edit Odd" })).toBeDisabled();
  });

  it("adds a value that must not be there already", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(EDITOR));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "New value" }));
    const dialog = await screen.findByRole("dialog");
    await user.type(await within(dialog).findByLabelText("Name"), "Fresh");
    await user.selectOptions(within(dialog).getByLabelText("Type"), "REG_SZ (text)");
    await user.type(within(dialog).getByLabelText("Data"), "hello");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/registry/change")).toHaveLength(1));
    expect(server.callsTo("POST /devices/:id/registry/change")[0]!.body).toMatchObject({ items: [{ action: "set_value", name: "Fresh", type: 1, value: { text: "hello" }, expect: { absent: true } }] });
  });

  it("creates a key inside the chosen one", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(EDITOR));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "New key" }));
    const dialog = await screen.findByRole("dialog");
    const create = within(dialog).getByRole("button", { name: "Create key" });
    expect(create).toBeDisabled();
    await user.type(await within(dialog).findByLabelText("Name of the new key"), "Sub\\Bad");
    expect(create).toBeDisabled();
    await user.clear(within(dialog).getByLabelText("Name of the new key"));
    await user.type(within(dialog).getByLabelText("Name of the new key"), "Child");
    await user.click(create);
    await waitFor(() => expect(server.callsTo("POST /devices/:id/registry/change")).toHaveLength(1));
    expect(server.callsTo("POST /devices/:id/registry/change")[0]!.body).toMatchObject({ items: [{ action: "create_key", path: ["SOFTWARE", "Vendor", "Child"] }] });
  });

  it("asks before it deletes a value, and says what a deleted key takes with it", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(EDITOR, {
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) =>
          ok(req.params.id === "r-prepare" ? prepare({ keys: 4, values: 9, lastWrite: "2026-11-02T03:04:05Z" }) : req.params.id === "r-change" ? changed("Count") : list()),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Delete Count" }));
    let dialog = await screen.findByRole("dialog");
    expect(await within(dialog).findByText(/Delete the value Count\?/)).toBeInTheDocument();
    expect(server.callsTo("POST /devices/:id/registry/change")).toHaveLength(0);
    await user.click(within(dialog).getByRole("button", { name: "Cancel" }));
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());

    await user.click(screen.getByRole("button", { name: "Delete key" }));
    dialog = await screen.findByRole("dialog");
    expect(await within(dialog).findByText(/4 keys \(this one and its subkeys\) with 9 values will be deleted/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/registry/change")).toHaveLength(1));
    expect(server.callsTo("POST /devices/:id/registry/change")[0]!.body).toMatchObject({ items: [{ action: "delete_key", path: ["SOFTWARE", "Vendor"], expect: { lastWrite: "2026-11-02T03:04:05Z" } }] });
  });

  it("does not delete a key it cannot back up whole", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, { "GET /job-runs/:id/result": (req: { params: Record<string, string> }) => ok(req.params.id === "r-prepare" ? prepare({ keys: 0, undeletable: "too large to back up: more than 1000 keys" }) : list()) }),
    );
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(screen.getByRole("button", { name: "Delete key" }));
    const dialog = await screen.findByRole("dialog");
    expect(await within(dialog).findByText(/cannot be deleted here/)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Delete" })).toBeDisabled();
  });

  it("needs the computer's name typed for a protected key, and says so", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(EDITOR, { "GET /job-runs/:id/result": (req: { params: Record<string, string> }) => ok(req.params.id === "r-prepare" ? prepare({ protected: true, why: "Windows start-up settings (Run)" }) : req.params.id === "r-change" ? changed("Count") : list()) }),
    );
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Edit Count" }));
    const dialog = await screen.findByRole("dialog");
    expect(await within(dialog).findByText("This key is protected")).toBeInTheDocument();
    const save = within(dialog).getByRole("button", { name: "Save" });
    expect(save).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/Type the computer’s name, PC-12/), "pc-12");
    expect(save).toBeEnabled();
    await user.click(save);
    await waitFor(() => expect(server.callsTo("POST /devices/:id/registry/change")).toHaveLength(1));
    expect(server.callsTo("POST /devices/:id/registry/change")[0]!.body).toMatchObject({ confirmName: "pc-12" });
  });

  it("asks for the name when the server says the key is protected, and shows what it refused", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(EDITOR, { "POST /devices/:id/registry/change": fail(422, "validation_failed", "Invalid input.", { confirmName: "Type the device's name, PC-12, to change a protected key." }) }));
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Edit Count" }));
    const dialog = await screen.findByRole("dialog");
    await within(dialog).findByLabelText("Data");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    expect(await within(dialog).findByText("Type the device's name, PC-12, to change a protected key.")).toBeInTheDocument();
  });

  it("shows why an item was not made", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, {
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) =>
          ok(req.params.id === "r-prepare" ? prepare() : req.params.id === "r-change" ? { ...changed("Count"), backups: [], outcomes: [{ i: 0, ok: false, code: "changed_since" }] } : list()),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await openVendor(user);
    await user.click(await screen.findByRole("button", { name: "Edit Count" }));
    const dialog = await screen.findByRole("dialog");
    await within(dialog).findByLabelText("Data");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    expect(await within(dialog).findByText(/It changed since you looked: read it again\./)).toBeInTheDocument();
    expect(within(dialog).getByText("Not made")).toBeInTheDocument();
  });
});

describe("importing a .reg file", () => {
  const PREVIEW = {
    hive: "HKLM", view: "64", bytes: 120, operations: 3, keysEnsured: 2, keysDeleted: 0, valuesSet: 1, valuesDeleted: 0, more: 0, protected: [] as string[],
    rows: [
      { line: 3, action: "create_key", path: ["SOFTWARE"], ensure: true },
      { line: 3, action: "create_key", path: ["SOFTWARE", "Vendor"], ensure: true },
      { line: 4, action: "set_value", path: ["SOFTWARE", "Vendor"], name: "Level", type: 4, size: 4 },
    ],
  };
  const file = () => new File(["Windows Registry Editor Version 5.00\n"], "x.reg", { type: "text/plain" });

  it("is for a holder of registry.edit", async () => {
    installFakeApi(routes(VIEWER));
    renderApp("/devices/d1?tab=registry");
    await screen.findByLabelText("Address");
    expect(screen.queryByRole("button", { name: "Import .reg" })).not.toBeInTheDocument();
  });

  it("previews what the file would do, then imports it as one change and says how it went", async () => {
    const user = userEvent.setup();
    const bodies: unknown[] = [];
    const server = installFakeApi(
      routes(EDITOR, {
        "POST /devices/:id/registry/import/preview": (req: { body: unknown }) => {
          bodies.push(req.body);
          return ok(PREVIEW);
        },
        "POST /devices/:id/registry/import": ok({ jobId: "j5", runId: "r-import", items: 3, protected: false, expiresAt: "2026-12-03T10:15:00Z" }),
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) =>
          ok(
            req.params.id === "r-import"
              ? { ...changed("Level"), backups: [], outcomes: [{ i: 0, ok: true, code: "unchanged" }, { i: 1, ok: true, code: "changed" }, { i: 2, ok: false, code: "access_denied" }] }
              : list(),
          ),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await user.click(await screen.findByRole("button", { name: "Import .reg" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByRole("button", { name: "Import" })).toBeDisabled();
    await user.upload(within(dialog).getByLabelText("Choose a .reg file"), file());
    const rows = await within(dialog).findByRole("table", { name: "Import operations" });
    expect(within(rows).getByText("Set value")).toBeInTheDocument();
    expect(within(rows).getByText("REG_DWORD")).toBeInTheDocument();
    expect(bodies[0]).toMatchObject({ view: "64", file: expect.any(String) });
    expect(server.callsTo("POST /devices/:id/registry/import")).toHaveLength(0);
    await user.click(within(dialog).getByRole("button", { name: "Import" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/registry/import")).toHaveLength(1));
    expect(server.callsTo("POST /devices/:id/registry/import")[0]!.body).toMatchObject({ view: "64", file: expect.any(String) });
    const outcome = await within(dialog).findByLabelText("Import outcome");
    expect(within(outcome).getByText("The import stopped")).toBeInTheDocument();
    expect(within(outcome).getByText(/1 made, 1 already as the file wants, 0 not tried/)).toBeInTheDocument();
    expect(within(outcome).getByText(/Item 3: Windows denied the change/)).toBeInTheDocument();
  });

  it("needs the computer's name for protected keys and refuses a file the server refuses", async () => {
    const user = userEvent.setup();
    let refuse = false;
    installFakeApi(
      routes(EDITOR, {
        "POST /devices/:id/registry/import/preview": () => (refuse ? fail(422, "validation_failed", "Invalid input.", { file: "Line 4: REG_LINK is not imported: a registry link is never written." }) : ok({ ...PREVIEW, protected: ["Windows start-up settings (Run)"] })),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    await user.click(await screen.findByRole("button", { name: "Import .reg" }));
    const dialog = await screen.findByRole("dialog");
    await user.upload(within(dialog).getByLabelText("Choose a .reg file"), file());
    expect(await within(dialog).findByText("This file touches protected keys")).toBeInTheDocument();
    const go = within(dialog).getByRole("button", { name: "Import" });
    expect(go).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/Type the computer’s name, PC-12/), "PC-12");
    expect(go).toBeEnabled();
    refuse = true;
    await user.upload(within(dialog).getByLabelText("Choose a .reg file"), file());
    expect(await within(dialog).findByText(/Line 4: REG_LINK is not imported/)).toBeInTheDocument();
  });
});

describe("the Changes list", () => {
  it("undoes a change after asking, and offers undo anyway when it changed since", async () => {
    const user = userEvent.setup();
    const undone: unknown[] = [];
    installFakeApi(
      routes(EDITOR, {
        "POST /job-runs/:id/registry/undo": (req: { body: unknown }) => {
          undone.push(req.body);
          return ok({ jobId: "j3", runId: "r-undo", items: 1, protected: false, expiresAt: "2026-12-03T10:15:00Z" });
        },
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) =>
          ok(req.params.id === "r-undo" ? { ...changed("Count"), backups: [], outcomes: [{ i: 0, ok: false, code: "changed_since" }] } : list()),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    const changes = await screen.findByRole("table", { name: "Registry changes" });
    expect(within(changes).getByText("Set value")).toBeInTheDocument();
    await user.click(within(changes).getByRole("button", { name: /Undo/ }));
    let dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/puts back what was there before/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Undo" }));
    await waitFor(() => expect(undone).toHaveLength(1));
    expect(undone[0]).toEqual({ anyway: false });
    expect(await screen.findByText(/You can undo it anyway/)).toBeInTheDocument();
    await user.click(within(await screen.findByRole("table", { name: "Registry changes" })).getByRole("button", { name: /Undo/ }));
    dialog = await screen.findByRole("dialog");
    await user.click(within(dialog).getByLabelText(/Undo anyway/));
    await user.click(within(dialog).getByRole("button", { name: "Undo anyway" }));
    await waitFor(() => expect(undone).toHaveLength(2));
    expect(undone[1]).toEqual({ anyway: true });
  });

  it("shows a change's data only when asked, masked values masked", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(EDITOR, {
        "GET /job-runs/:id/result": (req: { params: Record<string, string> }) =>
          ok(req.params.id === "r-old" ? { ...changed("Count"), backups: [{ i: 0, action: "set_value", path: ["a"], name: "Count", existed: true, type: 4, size: 4, data: "AwAAAA==" }] } : list()),
      }),
    );
    renderApp("/devices/d1?tab=registry");
    const changes = await screen.findByRole("table", { name: "Registry changes" });
    expect(screen.queryByRole("region", { name: "Change data" })).not.toBeInTheDocument();
    await user.click(within(changes).getByRole("button", { name: "Data" }));
    const region = await screen.findByRole("region", { name: "Change data" });
    expect(within(region).getByText(/Before: REG_DWORD, 0x00000003 \(3\)/)).toBeInTheDocument();
    expect(within(region).getByText(/After: REG_DWORD, 0x00000005 \(5\)/)).toBeInTheDocument();
  });
});
