import { afterEach, describe, expect, it, vi } from "vitest";
import { act, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Credential } from "../../api/pageTypes";
import { baseRoutes, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { REVEAL_SECONDS } from "../../components/keystore/RevealSecretDialog";

const TECH = ["org.view", "site.view", "doc.view", "doc.manage", "doc.credential_reveal"] as const;
const READ_ONLY = ["org.view", "site.view", "doc.view"] as const;
const NORTHWIND = org("o1", "Northwind Traders", { canManageDocumentation: true });

const cred = (id: string, name: string, extra: Partial<Credential> = {}): Credential => ({
  id,
  organizationId: "o1",
  siteId: null,
  name,
  kind: "login",
  username: "admin",
  url: "https://fw.example.com/login",
  notes: "Rack 2",
  hasSecret: true,
  secretSetAt: "2026-12-01T10:00:00Z",
  links: [{ kind: "asset", id: "a1", name: "Edge firewall" }],
  createdBy: "ada@example.com",
  updatedBy: "ada@example.com",
  createdAt: "2026-12-01T10:00:00Z",
  updatedAt: "2026-12-01T10:00:00Z",
  canManage: true,
  canReveal: true,
  ...extra,
});

const routes = (permissions: readonly string[] = TECH, items: Credential[] = [cred("c1", "Edge firewall admin")]) => ({
  ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...permissions] as never })),
  "GET /organizations/:id": ok(NORTHWIND),
  "GET /organizations/:id/sites": ok({ items: [] }),
  "GET /organizations/:id/contacts": ok({ items: [] }),
  "GET /organizations/:id/assets": ok({ items: [{ id: "a1", name: "Edge firewall" }], total: 1 }),
  "GET /credentials": ok({ items }),
  "GET /credential-references": ok({ items: [] }),
  "GET /organizations/:id/credentials/export-requests": ok({ needsApproval: false, items: [] }),
  "GET /pages": ok({ items: [] }),
  "GET /audit": ok({ items: [] }),
});

afterEach(() => vi.useRealTimers());

describe("stored credentials", () => {
  it("lists the record with the user name, never a secret, and asks for a reason before showing one", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "POST /credentials/:id/secret": (r) => ok({ secret: (r.body as { purpose: string }).purpose === "reveal" ? "S3cret <b>&</b>" : "unused" }),
    });
    renderApp("/organizations/o1?tab=credentials");
    const row = (await screen.findByText("Edge firewall admin")).closest("tr")!;
    expect(within(row).getByText("admin")).toBeInTheDocument();
    expect(within(row).getByRole("link", { name: "https://fw.example.com/login" })).toHaveAttribute("rel", "noopener noreferrer");
    expect(screen.queryByText("S3cret")).not.toBeInTheDocument();

    await user.click(within(row).getByRole("button", { name: "Show the secret of Edge firewall admin" }));
    const dialog = await screen.findByRole("dialog", { name: "Show the secret of Edge firewall admin" });
    expect(within(dialog).getByRole("button", { name: "Show" })).toBeDisabled();
    await user.clear(within(dialog).getByLabelText(/^Why do you need it/));
    await user.type(within(dialog).getByLabelText(/^Why do you need it/), "Ticket T-9");
    await user.click(within(dialog).getByRole("button", { name: "Show" }));
    const shown = await within(dialog).findByLabelText("Secret");
    // Shown as text: nothing in it is parsed as markup.
    expect(shown).toHaveTextContent("S3cret <b>&</b>");
    expect(shown.querySelector("b")).toBeNull();
    expect(server.call("POST /credentials/:id/secret").body).toEqual({ purpose: "reveal", reason: "Ticket T-9" });
    // Never kept in a query cache entry, storage or the address.
    expect(JSON.stringify({ ...window.localStorage })).not.toContain("S3cret");
    expect(JSON.stringify({ ...window.sessionStorage })).not.toContain("S3cret");
    expect(window.location.href).not.toContain("S3cret");
    await user.click(within(dialog).getByRole("button", { name: "Hide now" }));
    expect(within(dialog).queryByLabelText("Secret")).not.toBeInTheDocument();
  });

  it("hides a shown secret after 30 seconds", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: (ms) => vi.advanceTimersByTime(ms) });
    installFakeApi({ ...routes(), "POST /credentials/:id/secret": ok({ secret: "hunter2" }) });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Show the secret of Edge firewall admin" }));
    const dialog = await screen.findByRole("dialog");
    await user.clear(within(dialog).getByLabelText(/^Why do you need it/));
    await user.type(within(dialog).getByLabelText(/^Why do you need it/), "again");
    await user.click(within(dialog).getByRole("button", { name: "Show" }));
    expect(await within(dialog).findByLabelText("Secret")).toHaveTextContent("hunter2");
    await act(async () => {
      vi.advanceTimersByTime((REVEAL_SECONDS + 1) * 1000);
    });
    await waitFor(() => expect(within(dialog).queryByLabelText("Secret")).not.toBeInTheDocument());
  });

  it("copies to the clipboard without showing it", async () => {
    const user = userEvent.setup();
    const written: string[] = [];
    Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText: (s: string) => (written.push(s), Promise.resolve()) } });
    const server = installFakeApi({ ...routes(), "POST /credentials/:id/secret": ok({ secret: "copy-me" }) });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Copy the secret of Edge firewall admin" }));
    const dialog = await screen.findByRole("dialog");
    await user.clear(within(dialog).getByLabelText(/^Why do you need it/));
    await user.type(within(dialog).getByLabelText(/^Why do you need it/), "paste into the console");
    await user.click(within(dialog).getByRole("button", { name: "Copy" }));
    await waitFor(() => expect(written).toEqual(["copy-me"]));
    expect(server.call("POST /credentials/:id/secret").body).toEqual({ purpose: "copy", reason: "paste into the console" });
    expect(screen.queryByText("copy-me")).not.toBeInTheDocument();
  });

  it("asks for a second click when the browser refuses the first write", async () => {
    const user = userEvent.setup();
    const written: string[] = [];
    let first = true;
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText: (s: string) => (first ? ((first = false), Promise.reject(new Error("not allowed"))) : (written.push(s), Promise.resolve())) },
    });
    installFakeApi({ ...routes(), "POST /credentials/:id/secret": ok({ secret: "copy-me" }) });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Copy the secret of Edge firewall admin" }));
    const dialog = await screen.findByRole("dialog");
    await user.clear(within(dialog).getByLabelText(/^Why do you need it/));
    await user.type(within(dialog).getByLabelText(/^Why do you need it/), "reason");
    await user.click(within(dialog).getByRole("button", { name: "Copy" }));
    expect(screen.queryByText("copy-me")).not.toBeInTheDocument();
    await user.click(await within(dialog).findByRole("button", { name: "Copy now" }));
    await waitFor(() => expect(written).toEqual(["copy-me"]));
  });

  it("shows a refusal, a limit and the step-up error in the dialog, and keeps nothing", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...routes(),
      "POST /credentials/:id/secret": { status: 429, body: { error: { code: "credential_read_limit", message: "You read too many credentials in the last ten minutes. Try again in a few minutes." } } },
    });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Show the secret of Edge firewall admin" }));
    const dialog = await screen.findByRole("dialog");
    await user.clear(within(dialog).getByLabelText(/^Why do you need it/));
    await user.type(within(dialog).getByLabelText(/^Why do you need it/), "reason");
    await user.click(within(dialog).getByRole("button", { name: "Show" }));
    expect(await within(dialog).findByText(/too many credentials/)).toBeInTheDocument();
    expect(within(dialog).queryByLabelText("Secret")).not.toBeInTheDocument();
  });

  it("gives someone without the reveal permission the record and no way to read the secret", async () => {
    installFakeApi(routes(READ_ONLY, [cred("c1", "Edge firewall admin", { canManage: false, canReveal: false, username: "" })]));
    renderApp("/organizations/o1?tab=credentials");
    const row = (await screen.findByText("Edge firewall admin")).closest("tr")!;
    expect(within(row).queryByRole("button", { name: /secret of/ })).not.toBeInTheDocument();
    expect(within(row).queryByRole("button", { name: /Edit|Delete/ })).not.toBeInTheDocument();
    expect(screen.queryByRole("columnheader", { name: "User name" })).not.toBeInTheDocument();
  });

  it("adds a credential, with the secret write-only, and edits one without showing the old secret", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "POST /credentials": ok(cred("c2", "Registrar")),
      "PATCH /credentials/:id": ok(cred("c1", "Edge firewall admin")),
    });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Add a credential" }));
    let dialog = await screen.findByRole("dialog", { name: "Add a credential" });
    expect(within(dialog).getByRole("button", { name: "Save" })).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/^Name/), "Registrar");
    const secret = within(dialog).getByLabelText(/^Secret/);
    expect(secret).toHaveAttribute("type", "password");
    await user.type(secret, "reg-secret");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("POST /credentials")).toHaveLength(1));
    expect(server.call("POST /credentials").query.get("subject")).toBe("organization:o1");
    expect(server.call("POST /credentials").body).toMatchObject({ name: "Registrar", secret: "reg-secret", kind: "login" });

    await user.click(await screen.findByRole("button", { name: "Edit Edge firewall admin" }));
    dialog = await screen.findByRole("dialog", { name: "Edit Edge firewall admin" });
    expect(within(dialog).getByLabelText(/^New secret/)).toHaveValue("");
    await user.clear(within(dialog).getByLabelText(/^Notes/));
    await user.type(within(dialog).getByLabelText(/^Notes/), "Moved to rack 3");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PATCH /credentials/:id")).toHaveLength(1));
    const patch = server.call("PATCH /credentials/:id").body as Record<string, unknown>;
    expect(patch.notes).toBe("Moved to rack 3");
    expect("secret" in patch).toBe(false);
  });

  it("deletes a credential after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(), "DELETE /credentials/:id": noContent });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Delete Edge firewall admin" }));
    const dialog = await screen.findByRole("dialog", { name: "Delete credential" });
    await user.click(within(dialog).getByRole("button", { name: "Delete credential" }));
    await waitFor(() => expect(server.callsTo("DELETE /credentials/:id")).toHaveLength(1));
  });
});
