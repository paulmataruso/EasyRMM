import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { PasswordReference } from "../../api/pageTypes";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const DOC = ["org.view", "site.view", "doc.view", "doc.manage"] as const;
const READ = ["org.view", "site.view", "doc.view"] as const;
const NORTHWIND = org("o1", "Northwind Traders", { canManageDocumentation: true });

const ref = (id: string, name: string, extra: Partial<PasswordReference> = {}): PasswordReference => ({
  id,
  organizationId: "o1",
  siteId: null,
  name,
  manager: "bitwarden",
  managerName: "",
  vault: "Customers/Northwind",
  itemName: "fw01 admin",
  itemId: "7f3c-9e21",
  url: "https://vault.example.com/items/7f3c",
  notes: "Owner: IT lead",
  assets: [{ id: "a1", name: "Edge firewall", kind: "firewall", siteId: "s1" }],
  createdBy: "ada@example.com",
  updatedBy: "ada@example.com",
  createdAt: "2026-12-01T10:00:00Z",
  updatedAt: "2026-12-01T10:00:00Z",
  canManage: true,
  ...extra,
});

const routes = (permissions: readonly string[] = DOC, items: PasswordReference[] = [ref("r1", "Firewall admin login")]) => ({
  ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...permissions] as never })),
  "GET /organizations/:id": ok(NORTHWIND),
  "GET /organizations/:id/sites": ok({ items: [] }),
  "GET /organizations/:id/contacts": ok({ items: [] }),
  "GET /organizations/:id/assets": ok({ items: [{ id: "a1", name: "Edge firewall" }, { id: "a2", name: "Core switch" }], total: 2 }),
  "GET /credentials": ok({ items: [] }),
  "GET /credential-references": ok({ items }),
  "GET /organizations/:id/credentials/export-requests": ok({ needsApproval: false, items: [] }),
  "GET /pages": ok({ items: [] }),
  "GET /audit": ok({ items: [] }),
});

const dialog = (name: string) => screen.findByRole("dialog", { name });

describe("password manager references", () => {
  it("lists where a secret is kept, with a link that opens it and never a secret", async () => {
    installFakeApi(routes());
    renderApp("/organizations/o1?tab=credentials");
    const table = await screen.findByRole("table", { name: "Password manager references" });
    const row = within(table).getByText("Firewall admin login").closest("tr")!;
    expect(within(row).getByText("Bitwarden")).toBeInTheDocument();
    expect(within(row).getByText("Customers/Northwind / fw01 admin")).toBeInTheDocument();
    expect(within(row).getByText("7f3c-9e21")).toBeInTheDocument();
    expect(within(row).getByText("Edge firewall")).toBeInTheDocument();
    const open = within(row).getByRole("link", { name: "Open Firewall admin login in the password manager" });
    expect(open).toHaveAttribute("href", "https://vault.example.com/items/7f3c");
    expect(open).toHaveAttribute("rel", "noopener noreferrer");
    expect(open).toHaveAttribute("target", "_blank");
  });

  it("offers no change to someone who may only read", async () => {
    installFakeApi({
      ...routes(READ, [ref("r1", "Firewall admin login", { canManage: false })]),
      "GET /organizations/:id": ok(org("o1", "Northwind Traders", { canManageDocumentation: false })),
    });
    renderApp("/organizations/o1?tab=credentials");
    await screen.findByRole("table", { name: "Password manager references" });
    expect(screen.queryByRole("button", { name: "Add a reference" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Edit Firewall admin login" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Delete Firewall admin login" })).not.toBeInTheDocument();
  });

  it("adds a reference for another manager with its name and the assets it is for", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(DOC, []),
      "POST /credential-references": (r) => ({ status: 201, body: ref("r9", (r.body as { name: string }).name) }),
    });
    renderApp("/organizations/o1?tab=credentials");
    expect(await screen.findByText("No references")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Add a reference" }));
    const form = await dialog("New password manager reference");
    expect(within(form).getByRole("button", { name: "Add reference" })).toBeDisabled();
    await user.type(within(form).getByLabelText(/^Name/), "Wi-Fi key");
    await user.selectOptions(within(form).getByLabelText("Password manager"), "other");
    expect(within(form).getByRole("button", { name: "Add reference" })).toBeDisabled();
    await user.type(within(form).getByLabelText(/^Manager's name/), "Our own vault");
    await user.type(within(form).getByLabelText("Vault or collection"), "Shared");
    await user.type(within(form).getByLabelText("Link that opens the item"), "https://vault.example.com/i/1");
    await user.click(within(form).getByRole("checkbox", { name: "Edge firewall" }));
    await user.click(within(form).getByRole("button", { name: "Add reference" }));
    expect(await screen.findByText("Reference added.")).toBeInTheDocument();
    const call = server.call("POST /credential-references");
    expect(call.query.get("subject")).toBe("organization:o1");
    expect(call.body).toEqual({ name: "Wi-Fi key", manager: "other", managerName: "Our own vault", vault: "Shared", itemName: "", itemId: "", url: "https://vault.example.com/i/1", notes: "", assets: ["a1"] });
  });

  it("shows the server's refusal of a link beside the field", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...routes(DOC, []),
      "POST /credential-references": fail(422, "validation_failed", "Check the details.", { url: "Enter an https:// address without a query or a fragment: the link that opens the item." }),
    });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Add a reference" }));
    const form = await dialog("New password manager reference");
    await user.type(within(form).getByLabelText(/^Name/), "x");
    await user.type(within(form).getByLabelText("Link that opens the item"), "http://x.example.com");
    await user.click(within(form).getByRole("button", { name: "Add reference" }));
    expect(await within(form).findByText(/Enter an https:\/\/ address/)).toBeInTheDocument();
  });

  it("warns about notes that look like a secret and offers a reference instead", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(DOC, []),
      "POST /credential-references": (r) =>
        (r.body as { acknowledgeSecrets?: boolean }).acknowledgeSecrets
          ? { status: 201, body: ref("r9", "Router") }
          : { status: 409, body: { error: { code: "secret_like_text", message: "Some lines look like a password.", lines: [2] } } },
    });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Add a reference" }));
    const form = await dialog("New password manager reference");
    await user.type(within(form).getByLabelText(/^Name/), "Router");
    await user.type(within(form).getByLabelText("Notes"), "Owner: IT{Enter}password: hunter2");
    await user.click(within(form).getByRole("button", { name: "Add reference" }));
    const warning = await dialog("This looks like a password or a key");
    expect(within(warning).getByLabelText("Lines that look like secrets")).toHaveTextContent("Line 2: password: hunter2");
    await user.click(within(warning).getByRole("button", { name: "Save anyway" }));
    expect(await screen.findByText("Reference added.")).toBeInTheDocument();
    expect(server.callsTo("POST /credential-references").at(-1)!.body).toMatchObject({ acknowledgeSecrets: true });
  });

  it("edits a reference with what it changed and deletes one after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "PATCH /credential-references/:id": (r) => ok({ ...ref("r1", "Firewall admin login"), ...(r.body as object) }),
      "DELETE /credential-references/:id": noContent,
    });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Edit Firewall admin login" }));
    const form = await dialog("Edit reference");
    expect(within(form).getByRole("checkbox", { name: "Edge firewall" })).toBeChecked();
    await user.clear(within(form).getByLabelText("Vault or collection"));
    await user.type(within(form).getByLabelText("Vault or collection"), "Customers/Acme");
    await user.click(within(form).getByRole("checkbox", { name: "Edge firewall" }));
    await user.click(within(form).getByRole("button", { name: "Save changes" }));
    expect(await screen.findByText("Reference updated.")).toBeInTheDocument();
    expect(server.call("PATCH /credential-references/:id").body).toMatchObject({ vault: "Customers/Acme", assets: [] });

    await user.click(screen.getByRole("button", { name: "Delete Firewall admin login" }));
    const confirm = await dialog("Delete reference");
    expect(server.callsTo("DELETE /credential-references/:id")).toHaveLength(0);
    await user.click(within(confirm).getByRole("button", { name: "Delete reference" }));
    await waitFor(() => expect(server.callsTo("DELETE /credential-references/:id")).toHaveLength(1));
  });

  it("is on a site's Credentials tab too, for that site", async () => {
    installFakeApi({
      ...routes(),
      "GET /sites/:id": ok({ id: "s1", organizationId: "o1", organizationName: "Northwind Traders", name: "Head office", canManageDocumentation: true }),
    });
    renderApp("/sites/s1?tab=credentials");
    expect(await screen.findByRole("table", { name: "Password manager references" })).toBeInTheDocument();
  });
});
