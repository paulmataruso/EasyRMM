import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { FieldDef, FieldValue, ImportResult } from "../../api/customFieldTypes";
import { baseRoutes, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { contact, org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const DOC = ["org.view", "org.manage", "site.view", "site.manage", "doc.view", "doc.manage"] as const;
const NORTHWIND = org("o1", "Northwind Traders", { canManageDocumentation: true });
const HQ = site("s1", "o1", "Head office", { canManageDocumentation: true });

const def = (id: string, key: string, label: string, extra: Partial<FieldDef> = {}): FieldDef => ({
  id, organizationId: "o1", shared: false, subject: "organization", assetKinds: [], label, key, type: "text", choices: [], required: false, position: 0, canManage: true, ...extra,
});
const value = (d: FieldDef, v: string | null): FieldValue => ({ ...d, value: v });

const routes = (permissions: readonly string[] = DOC) => ({
  ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...permissions] as never })),
  "GET /organizations/:id": ok(NORTHWIND),
  "GET /organizations/:id/sites": ok({ items: [HQ] }),
  "GET /organizations/:id/contacts": ok({ items: [] }),
  "GET /custom-field-values": ok({ items: [] }),
  "GET /audit": ok({ items: [] }),
});

describe("custom field values", () => {
  it("shows an organization's fields on its overview and saves only what changed", async () => {
    const user = userEvent.setup();
    const tier = def("f1", "tier", "Tier", { type: "choice", choices: ["Gold", "Silver"], required: true });
    const opened = def("f2", "opened", "Customer since", { type: "date" });
    const server = installFakeApi({
      ...routes(),
      "GET /custom-field-values": ok({ items: [value(tier, "Gold"), value(opened, null)] }),
      "PUT /custom-field-values": ok({ items: [] }),
    });
    renderApp("/organizations/o1");
    const card = (await screen.findByRole("heading", { name: "Custom fields" })).closest("section")!;
    expect(server.call("GET /custom-field-values").query.get("subject")).toBe("organization:o1");
    expect(within(card).getByLabelText("Tier *")).toHaveValue("Gold");
    const saveButton = within(card).getByRole("button", { name: "Save custom fields" });
    expect(saveButton).toBeDisabled();
    await user.type(within(card).getByLabelText("Customer since"), "2021-05-01");
    await user.click(saveButton);
    expect(await screen.findByText("Custom fields saved.")).toBeInTheDocument();
    expect(server.call("PUT /custom-field-values").body).toEqual({ values: { opened: "2021-05-01" } });
    expect(server.call("PUT /custom-field-values").query.get("subject")).toBe("organization:o1");
  });

  it("shows nothing where no field applies, and only reads for someone who may not change", async () => {
    installFakeApi(routes());
    renderApp("/organizations/o1");
    await screen.findByRole("heading", { name: "Primary and emergency contacts" });
    expect(screen.queryByRole("heading", { name: "Custom fields" })).not.toBeInTheDocument();
  });

  it("reads without inputs when the viewer cannot manage documentation", async () => {
    const note = def("f3", "tier", "Tier");
    installFakeApi({
      ...routes(["org.view", "site.view", "doc.view"]),
      "GET /organizations/:id": ok({ ...NORTHWIND, canManageDocumentation: false }),
      "GET /custom-field-values": ok({ items: [value(note, "Gold")] }),
    });
    renderApp("/organizations/o1");
    const card = (await screen.findByRole("heading", { name: "Custom fields" })).closest("section")!;
    expect(within(card).getByText("Gold")).toBeInTheDocument();
    expect(within(card).queryByRole("textbox")).not.toBeInTheDocument();
  });

  it("offers a contact's fields in its edit form", async () => {
    const user = userEvent.setup();
    const nick = def("f4", "nickname", "Nickname", { subject: "contact" });
    const server = installFakeApi({
      ...routes(),
      "GET /organizations/:id/contacts": ok({ items: [contact("c1", "Pat Example", { canManage: true })] }),
      "GET /custom-field-values": ok({ items: [value(nick, "Patty")] }),
    });
    renderApp("/organizations/o1?tab=contacts");
    await user.click(await screen.findByRole("button", { name: /Edit Pat Example/ }));
    const form = await screen.findByRole("dialog", { name: "Edit contact" });
    expect(await within(form).findByLabelText("Nickname")).toHaveValue("Patty");
    expect(server.call("GET /custom-field-values").query.get("subject")).toBe("contact:c1");
  });
});

describe("the Custom fields tab", () => {
  it("lists the organization's fields and the shared ones, and adds one with its key made from the label", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "GET /organizations/:id/custom-fields": ok({ items: [def("f1", "tier", "Tier"), def("f9", "cost_centre", "Cost centre", { shared: true, organizationId: null, subject: "asset", canManage: false })] }),
      "GET /custom-fields": ok({ items: [def("f9", "cost_centre", "Cost centre", { shared: true, organizationId: null, subject: "asset", canManage: false })] }),
      "POST /organizations/:id/custom-fields": { status: 201, body: def("f5", "rack_units", "Rack units", { subject: "asset" }) },
    });
    renderApp("/organizations/o1?tab=custom-fields");
    const mine = await screen.findByRole("table", { name: "This organization's custom fields" });
    expect(within(mine).getAllByRole("row")).toHaveLength(2);
    const shared = screen.getByRole("table", { name: "Shared custom fields" });
    expect(within(shared).getByText("Cost centre")).toBeInTheDocument();
    // Shared fields are changed by those who manage platform settings only.
    expect(within(shared).queryByRole("button", { name: /^Edit/ })).not.toBeInTheDocument();
    expect(screen.getAllByRole("button", { name: "Add a field" })).toHaveLength(1);

    await user.click(screen.getByRole("button", { name: "Add a field" }));
    const form = await screen.findByRole("dialog", { name: "Add a custom field" });
    await user.type(within(form).getByLabelText(/^Label/), "Rack units");
    expect(within(form).getByLabelText(/^Key/)).toHaveValue("rack_units");
    await user.selectOptions(within(form).getByLabelText("Type"), "number");
    await user.click(within(form).getByLabelText("laptop"));
    await user.click(within(form).getByRole("button", { name: "Save" }));
    expect(await screen.findByText("Custom field saved.")).toBeInTheDocument();
    expect(server.call("POST /organizations/:id/custom-fields").body).toEqual({
      subject: "asset", label: "Rack units", key: "rack_units", type: "number", choices: [], assetKinds: ["laptop"], required: false, position: 0,
    });
  });

  it("lets a person who manages platform settings add a shared field and delete one", async () => {
    const user = userEvent.setup();
    const sharedDef = def("f9", "cost_centre", "Cost centre", { shared: true, organizationId: null, subject: "asset" });
    const server = installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: true, permissions: [...DOC, "settings.manage"] as never })),
      ...routes([...DOC, "settings.manage"]),
      "GET /organizations/:id/custom-fields": ok({ items: [sharedDef] }),
      "GET /custom-fields": ok({ items: [sharedDef] }),
      "POST /custom-fields": { status: 201, body: sharedDef },
      "DELETE /custom-fields/:id": noContent,
    });
    renderApp("/organizations/o1?tab=custom-fields");
    const shared = await screen.findByRole("table", { name: "Shared custom fields" });
    await user.click(within(shared).getByRole("button", { name: "Delete Cost centre" }));
    const confirm = await screen.findByRole("dialog", { name: "Delete custom field" });
    expect(confirm).toHaveTextContent("in every organization");
    await user.click(within(confirm).getByRole("button", { name: "Delete field" }));
    await waitFor(() => expect(server.call("DELETE /custom-fields/:id").params.id).toBe("f9"));
    const adds = screen.getAllByRole("button", { name: "Add a field" });
    await user.click(adds[adds.length - 1]!);
    expect(await screen.findByRole("dialog", { name: "Add a shared custom field" })).toBeInTheDocument();
  });
});

describe("importing from CSV", () => {
  const result = (extra: Partial<ImportResult> = {}): ImportResult => ({ dryRun: true, applied: false, rows: 2, created: 2, updated: 0, unchanged: 0, errors: [], ...extra });

  it("checks the file first, lists the problems, and imports only a clean file", async () => {
    const user = userEvent.setup();
    let call = 0;
    const server = installFakeApi({
      ...routes(),
      "POST /organizations/:id/contacts/import": (r) => {
        call++;
        if (call === 1) return ok(result({ errors: [{ row: 2, column: "email", message: "Enter one email address, such as help@example.com." }] }));
        return ok(r.query.get("dryRun") === "false" ? result({ dryRun: false, applied: true }) : result());
      },
    });
    renderApp("/organizations/o1?tab=contacts");
    await user.click(await screen.findByRole("button", { name: "Import" }));
    const dialog = await screen.findByRole("dialog", { name: "Import contacts" });
    expect(within(dialog).getByRole("link", { name: /Download the current contacts as CSV/ })).toHaveAttribute("href", "/api/v1/organizations/o1/contacts/export");
    expect(within(dialog).getByRole("button", { name: "Import" })).toBeDisabled();

    await user.upload(within(dialog).getByLabelText("Choose a CSV file"), new File(["name,email\nAnn,nope\n"], "contacts.csv", { type: "text/csv" }));
    const problems = await within(dialog).findByRole("table", { name: "Problems in the file" });
    expect(within(problems).getByText("Enter one email address, such as help@example.com.")).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Import" })).toBeDisabled();
    expect(server.call("POST /organizations/:id/contacts/import").query.get("dryRun")).toBe("true");

    await user.upload(within(dialog).getByLabelText("Choose a CSV file"), new File(["name\nAnn\nBea\n"], "fixed.csv", { type: "text/csv" }));
    expect(await within(dialog).findByText("2 rows: 2 to add, 0 to change, 0 already as they are.")).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Import 2 rows" }));
    expect(await screen.findByText("Imported 2 rows: 2 added, 0 changed.")).toBeInTheDocument();
    expect(server.callsTo("POST /organizations/:id/contacts/import").map((c) => c.query.get("dryRun"))).toEqual(["true", "true", "false"]);
  });
});
