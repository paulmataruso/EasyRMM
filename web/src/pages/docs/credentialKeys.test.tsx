import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const ADMIN = ["org.view", "site.view", "doc.view", "doc.manage", "doc.credential_reveal", "org.manage"] as const;
const NORTHWIND = org("o1", "Northwind Traders", { canManageDocumentation: true, canManage: true });

const routes = (o = NORTHWIND) => ({
  ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...ADMIN] as never })),
  "GET /organizations/:id": ok(o),
  "GET /organizations/:id/sites": ok({ items: [] }),
  "GET /organizations/:id/contacts": ok({ items: [] }),
  "GET /organizations/:id/assets": ok({ items: [], total: 0 }),
  "GET /credentials": ok({ items: [] }),
  "GET /credential-references": ok({ items: [] }),
  "GET /organizations/:id/credentials/export-requests": ok({ needsApproval: false, items: [] }),
  "GET /pages": ok({ items: [] }),
  "GET /audit": ok({ items: [] }),
});

const saved: Blob[] = [];
const clicked: string[] = [];
beforeEach(() => {
  saved.length = 0;
  clicked.length = 0;
  vi.stubGlobal(
    "URL",
    Object.assign(URL, {
      createObjectURL: (blob: Blob) => (saved.push(blob), "blob:file"),
      revokeObjectURL: () => undefined,
    }),
  );
  vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(function (this: HTMLAnchorElement) {
    clicked.push(this.download);
  });
});
afterEach(() => vi.restoreAllMocks());

describe("credential key, export and import", () => {
  it("is offered to an organization administrator only", async () => {
    installFakeApi(routes({ ...NORTHWIND, canManage: false }));
    renderApp("/organizations/o1?tab=credentials");
    await screen.findByText("No credentials stored");
    expect(screen.queryByRole("button", { name: "Export credentials" })).not.toBeInTheDocument();
  });

  it("rotates the key after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(), "POST /organizations/:id/credentials/rotate-key": { status: 202, body: { rotating: true } } });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Rotate the key" }));
    expect(server.callsTo("POST /organizations/:id/credentials/rotate-key")).toHaveLength(0);
    await user.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Rotate" }));
    await waitFor(() => expect(server.call("POST /organizations/:id/credentials/rotate-key").path).toBe("/organizations/o1/credentials/rotate-key"));
  });

  it("exports under a passphrase typed twice, and saves the file", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(), "POST /organizations/:id/credentials/export": ok({ format: "easyrmm-credentials-export-v1" }) });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Export credentials" }));
    const dialog = await screen.findByRole("dialog", { name: "Export the credentials" });
    const go = within(dialog).getByRole("button", { name: "Export" });
    expect(go).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/^Passphrase(?! again)/), "correct horse battery");
    await user.type(within(dialog).getByLabelText(/^Passphrase again/), "correct horse");
    expect(within(dialog).getByText("The two passphrases differ.")).toBeInTheDocument();
    expect(go).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/^Passphrase again/), " battery");
    await user.click(go);
    await waitFor(() => expect(clicked).toHaveLength(1));
    expect(clicked[0]).toMatch(/^credentials-\d{4}-\d{2}-\d{2}\.easyrmm-credentials$/);
    expect(server.call("POST /organizations/:id/credentials/export").body).toEqual({ passphrase: "correct horse battery" });
    expect(saved).toHaveLength(1);
  });

  it("shows the keystore's refusal of an export", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes(), "POST /organizations/:id/credentials/export": fail(409, "no_credentials", "This organization has no stored credentials to export.") });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Export credentials" }));
    const dialog = await screen.findByRole("dialog");
    await user.type(within(dialog).getByLabelText(/^Passphrase(?! again)/), "correct horse battery");
    await user.type(within(dialog).getByLabelText(/^Passphrase again/), "correct horse battery");
    await user.click(within(dialog).getByRole("button", { name: "Export" }));
    expect(await within(dialog).findByText("This organization has no stored credentials to export.")).toBeInTheDocument();
    expect(clicked).toHaveLength(0);
  });

  it("checks a file first and restores only after the check", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "POST /organizations/:id/credentials/import": (r) =>
        ok({ valid: true, total: 3, created: (r.body as { checkOnly: boolean }).checkOnly ? 2 : 2, existing: 1, checkOnly: (r.body as { checkOnly: boolean }).checkOnly }),
    });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Import credentials" }));
    const dialog = await screen.findByRole("dialog", { name: "Import credentials" });
    expect(within(dialog).getByRole("button", { name: "Restore" })).toBeDisabled();
    const file = new File([JSON.stringify({ format: "easyrmm-credentials-export-v1", records: [] })], "customer.easyrmm-credentials");
    await user.upload(within(dialog).getByLabelText("Credential export file"), file);
    expect(await within(dialog).findByText("customer.easyrmm-credentials")).toBeInTheDocument();
    await user.type(within(dialog).getByLabelText(/^Passphrase(?! again)/), "correct horse battery");
    await user.click(within(dialog).getByRole("button", { name: "Check the file" }));
    expect(await within(dialog).findByText(/The file opens\. It holds 3 credentials: 2 to restore, 1 already here/)).toBeInTheDocument();
    expect((server.call("POST /organizations/:id/credentials/import").body as { checkOnly: boolean }).checkOnly).toBe(true);
    await user.click(within(dialog).getByRole("button", { name: "Restore" }));
    await waitFor(() => expect(server.callsTo("POST /organizations/:id/credentials/import")).toHaveLength(2));
    expect(server.callsTo("POST /organizations/:id/credentials/import")[1]!.body).toMatchObject({ checkOnly: false, passphrase: "correct horse battery" });
  });

  it("refuses a file that is not JSON and shows a wrong passphrase", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes(), "POST /organizations/:id/credentials/import": fail(422, "validation_failed", "Validation failed.", { passphrase: "The passphrase is wrong or the file is damaged." }) });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Import credentials" }));
    const dialog = await screen.findByRole("dialog");
    const input = within(dialog).getByLabelText("Credential export file");
    await user.upload(input, new File(["not json"], "bad.easyrmm-credentials"));
    expect(await within(dialog).findByText("This is not a credential export.")).toBeInTheDocument();
    await user.upload(input, new File(["{}"], "ok.easyrmm-credentials"));
    await user.type(within(dialog).getByLabelText(/^Passphrase(?! again)/), "another long passphrase");
    await user.click(within(dialog).getByRole("button", { name: "Check the file" }));
    expect(await within(dialog).findByText("The passphrase is wrong or the file is damaged.")).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Restore" })).toBeDisabled();
  });

  it("asks for approval first where the two-person rule is on, and spends an approval once", async () => {
    const user = userEvent.setup();
    const req = (extra: object) => ({ id: "q1", requester: "ada@example.com", reason: "customer left", state: "pending", createdAt: "2026-12-03T10:00:00Z", mine: true, canDecide: false, usable: false, ...extra });
    let items = [req({})];
    const server = installFakeApi({
      ...routes(),
      "GET /organizations/:id/credentials/export-requests": () => ok({ needsApproval: true, items }),
      "POST /organizations/:id/credentials/export-requests": () => ({ status: 201, body: req({}) }),
      "POST /organizations/:id/credentials/export": ok({ format: "easyrmm-credentials-export-v1" }),
    });
    renderApp("/organizations/o1?tab=credentials");
    expect(await screen.findByText(/need a second person/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Ask to export credentials" }));
    const ask = await screen.findByRole("dialog", { name: "Ask to export the credentials" });
    await user.type(within(ask).getByLabelText(/^Why do you need it/), "customer left");
    items = [req({ state: "approved", usable: true })]; // approved by the time the list is read again
    await user.click(within(ask).getByRole("button", { name: "Ask" }));
    await waitFor(() => expect(server.call("POST /organizations/:id/credentials/export-requests").body).toEqual({ reason: "customer left" }));
    // Once approved, it can be spent: the export carries the request's ID.
    await user.click(await screen.findByRole("button", { name: "Export now" }));
    const dialog = await screen.findByRole("dialog", { name: "Export the credentials" });
    await user.type(within(dialog).getByLabelText(/^Passphrase(?! again)/), "correct horse battery");
    await user.type(within(dialog).getByLabelText(/^Passphrase again/), "correct horse battery");
    await user.click(within(dialog).getByRole("button", { name: "Export" }));
    await waitFor(() => expect(server.call("POST /organizations/:id/credentials/export").body).toEqual({ passphrase: "correct horse battery", requestId: "q1" }));
  });

  it("lets another administrator approve or deny a request", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "GET /organizations/:id/credentials/export-requests": ok({
        needsApproval: true,
        items: [{ id: "q2", requester: "bob@example.com", reason: "offboarding", state: "pending", createdAt: "2026-12-03T10:00:00Z", mine: false, canDecide: true, usable: false }],
      }),
      "POST /credential-export-requests/:id/approve": ok({}),
      "POST /credential-export-requests/:id/deny": ok({}),
    });
    renderApp("/organizations/o1?tab=credentials");
    const list = await screen.findByRole("list", { name: "Export requests" });
    expect(within(list).getByText(/bob@example.com: offboarding/)).toBeInTheDocument();
    await user.click(within(list).getByRole("button", { name: "Approve" }));
    await waitFor(() => expect(server.callsTo("POST /credential-export-requests/:id/approve")).toHaveLength(1));
    await user.click(within(list).getByRole("button", { name: "Deny" }));
    await waitFor(() => expect(server.callsTo("POST /credential-export-requests/:id/deny")).toHaveLength(1));
  });
});
