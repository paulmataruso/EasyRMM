import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { device, org } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import type { LibraryEntry } from "./tabs/SshKeysTab";

const NORTHWIND = org("o1", "Northwind Traders", {});
const ADMIN = ["org.view", "site.view", "device.view", "device.harden"] as const;
const VIEWER = ["org.view", "site.view", "device.view"] as const;

const key = (id: string, name: string, extra: Partial<LibraryEntry> = {}): LibraryEntry => ({
  id,
  organizationId: "o1",
  name,
  keyType: "ed25519",
  bits: 256,
  fingerprint: "SHA256:abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG",
  publicKey: "ssh-ed25519 AAAAC3Nza",
  comment: "ops",
  origin: "generated",
  hasPrivate: true,
  createdBy: "ada@example.com",
  createdAt: "2026-12-01T10:00:00Z",
  ...extra,
});

const ready = { state: "ready", orgCredentialKey: true, canSeal: true, canOpen: true };

const routes = (permissions: readonly string[] = ADMIN, keys: LibraryEntry[] = [key("k1", "ops key"), key("k2", "partner", { hasPrivate: false, origin: "imported" })]) => ({
  ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...permissions] as never })),
  "GET /organizations/:id": ok(NORTHWIND),
  "GET /organizations/:id/sites": ok({ items: [] }),
  "GET /organizations/:id/contacts": ok({ items: [] }),
  "GET /organizations/:id/ssh-keys": ok({ keys }),
  "GET /organizations/:id/keystore-readiness": ok(ready),
  "GET /devices": ok({ items: [device("d1", "web-1", { platform: "linux" }), device("d2", "dc-1", { platform: "windows" })], total: 2 }),
  "GET /audit": ok({ items: [] }),
});

const open = async (name: string) => {
  const user = userEvent.setup();
  const row = (await screen.findByText(name)).closest("tr")!;
  await user.click(within(row).getByRole("button", { name: `Actions for ${name}` }));
  return { user, menu: await screen.findByRole("menu") };
};

describe("SSH keys tab", () => {
  it("lists the library and says which keys keep a private half", async () => {
    installFakeApi(routes());
    renderApp("/organizations/o1?tab=ssh-keys");
    const row = (await screen.findByText("ops key")).closest("tr")!;
    expect(within(row).getByText("Sealed in the keystore")).toBeInTheDocument();
    expect(within(screen.getByText("partner").closest("tr")!).getByText("Public key only")).toBeInTheDocument();
  });

  it("shows a no-access state, not an error, to someone who may not harden", async () => {
    installFakeApi(routes(VIEWER));
    renderApp("/organizations/o1?tab=ssh-keys");
    expect(await screen.findByText("No access to the key library")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Make a key" })).not.toBeInTheDocument();
  });

  it("shows the same state when the server refuses the list", async () => {
    installFakeApi({ ...routes(), "GET /organizations/:id/ssh-keys": fail(403, "forbidden", "No.") });
    renderApp("/organizations/o1?tab=ssh-keys");
    expect(await screen.findByText("No access to the key library")).toBeInTheDocument();
  });

  it("makes an RSA key with its size", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(), "POST /organizations/:id/ssh-keys": () => ({ status: 201, body: key("k3", "new") }) });
    renderApp("/organizations/o1?tab=ssh-keys");
    await user.click(await screen.findByRole("button", { name: "Make a key" }));
    const dialog = await screen.findByRole("dialog", { name: "Make a key" });
    await user.type(within(dialog).getByLabelText(/^Name/), "new");
    await user.selectOptions(within(dialog).getByLabelText("Type"), "rsa");
    await user.selectOptions(within(dialog).getByLabelText("Size"), "4096");
    await user.click(within(dialog).getByRole("button", { name: "Make the key" }));
    await waitFor(() => expect(server.call("POST /organizations/:id/ssh-keys").body).toEqual({ name: "new", type: "rsa", bits: 4096, comment: "" }));
  });

  it("imports a private key", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(), "POST /organizations/:id/ssh-keys/import": () => ({ status: 201, body: key("k3", "in") }) });
    renderApp("/organizations/o1?tab=ssh-keys");
    await user.click(await screen.findByRole("button", { name: "Import a key" }));
    const dialog = await screen.findByRole("dialog", { name: "Import a key" });
    await user.type(within(dialog).getByLabelText(/^Name/), "in");
    await user.selectOptions(within(dialog).getByLabelText("What you have"), "private");
    await user.type(within(dialog).getByLabelText("Private key"), "PEM");
    await user.click(within(dialog).getByRole("button", { name: "Import" }));
    await waitFor(() => expect(server.call("POST /organizations/:id/ssh-keys/import").body).toEqual({ name: "in", comment: "", privateKey: "PEM" }));
  });

  it("renames a key", async () => {
    const server = installFakeApi({ ...routes(), "PATCH /ssh-keys/:id": ok(key("k1", "renamed")) });
    renderApp("/organizations/o1?tab=ssh-keys");
    const { user, menu } = await open("ops key");
    await user.click(within(menu).getByRole("menuitem", { name: "Rename…" }));
    const dialog = await screen.findByRole("dialog");
    await user.clear(within(dialog).getByLabelText(/^Name/));
    await user.type(within(dialog).getByLabelText(/^Name/), "renamed");
    await user.click(within(dialog).getByRole("button", { name: "Rename" }));
    await waitFor(() => expect(server.call("PATCH /ssh-keys/:id").body).toEqual({ name: "renamed" }));
  });

  it("deletes only when the key's name is typed", async () => {
    const server = installFakeApi({ ...routes(), "POST /ssh-keys/:id/delete": noContent });
    renderApp("/organizations/o1?tab=ssh-keys");
    const { user, menu } = await open("ops key");
    await user.click(within(menu).getByRole("menuitem", { name: "Delete…" }));
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Delete the key" });
    expect(go).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/^Type/), "ops key");
    await user.click(go);
    await waitFor(() => expect(server.call("POST /ssh-keys/:id/delete").body).toEqual({ confirm: "ops key" }));
  });

  it("shows a private key only after a reason and the typed name, and holds it in the dialog alone", async () => {
    const server = installFakeApi({ ...routes(), "POST /ssh-keys/:id/reveal": ok({ privateKey: "-----BEGIN <b>KEY-----" }) });
    renderApp("/organizations/o1?tab=ssh-keys");
    const { user, menu } = await open("ops key");
    await user.click(within(menu).getByRole("menuitem", { name: "Show the private key…" }));
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Show" });
    expect(go).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/^Why do you need it/), "T-1");
    await user.type(within(dialog).getByLabelText(/^Type/), "ops key");
    await user.click(go);
    const shown = await within(dialog).findByLabelText("Private key");
    expect(shown).toHaveTextContent("-----BEGIN <b>KEY-----");
    expect(shown.querySelector("b")).toBeNull();
    expect(server.call("POST /ssh-keys/:id/reveal").body).toEqual({ reason: "T-1", confirm: "ops key" });
    expect(JSON.stringify({ ...window.localStorage, ...window.sessionStorage })).not.toContain("BEGIN");
  });

  it("downloads a private key as a file", async () => {
    const saved: Blob[] = [];
    Object.defineProperty(URL, "createObjectURL", { configurable: true, writable: true, value: (b: Blob) => (saved.push(b), "blob:k") });
    Object.defineProperty(URL, "revokeObjectURL", { configurable: true, writable: true, value: () => {} });
    const server = installFakeApi({ ...routes(), "POST /ssh-keys/:id/download": () => ({ status: 200, body: "KEYTEXT" }) });
    renderApp("/organizations/o1?tab=ssh-keys");
    const { user, menu } = await open("ops key");
    await user.click(within(menu).getByRole("menuitem", { name: "Download the private key…" }));
    const dialog = await screen.findByRole("dialog");
    await user.type(within(dialog).getByLabelText(/^Why do you need it/), "T-2");
    await user.type(within(dialog).getByLabelText(/^Type/), "ops key");
    await user.click(within(dialog).getByRole("button", { name: "Download" }));
    await waitFor(() => expect(server.callsTo("POST /ssh-keys/:id/download")).toHaveLength(1));
    await waitFor(() => expect(saved).toHaveLength(1));
  });

  it("keeps saving available but not showing while the keystore is sealed", async () => {
    installFakeApi({ ...routes(), "GET /organizations/:id/keystore-readiness": ok({ state: "sealed", orgCredentialKey: true, canSeal: true, canOpen: false }) });
    renderApp("/organizations/o1?tab=ssh-keys");
    expect(await screen.findByText(/New secrets can still be saved/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Make a key" })).toBeEnabled();
    const { menu } = await open("ops key");
    expect(within(menu).getByRole("menuitem", { name: "Show the private key…" })).toHaveAttribute("aria-disabled", "true");
  });

  it("adds a key to a Linux computer only", async () => {
    let polls = 0;
    const job = (finished: boolean, ok: boolean) => ({ id: "j1", finished, total: 1, counts: { queued: 0, sent: 0, running: finished ? 0 : 1, succeeded: ok ? 1 : 0, failed: !finished || ok ? 0 : 1, timed_out: 0, canceled: 0, expired: 0, lost: 0 } });
    const server = installFakeApi({
      ...routes(),
      "POST /ssh-keys/:id/deploy": () => ({ status: 202, body: { jobId: "j1" } }),
      "GET /jobs/:id": () => ({ status: 200, body: polls++ === 0 ? job(false, false) : job(true, true) }),
    });
    renderApp("/organizations/o1?tab=ssh-keys");
    const { user, menu } = await open("ops key");
    await user.click(within(menu).getByRole("menuitem", { name: "Add to a computer…" }));
    const dialog = await screen.findByRole("dialog");
    await within(dialog).findByRole("option", { name: /web-1/ });
    expect(within(dialog).queryByRole("option", { name: /dc-1/ })).not.toBeInTheDocument();
    await user.selectOptions(within(dialog).getByLabelText("Computer"), "d1");
    await user.type(within(dialog).getByLabelText("Account"), "admin");
    await user.click(within(dialog).getByRole("button", { name: "Add the key" }));
    await waitFor(() => expect(server.call("POST /ssh-keys/:id/deploy").body).toEqual({ deviceId: "d1", linuxUser: "admin" }));
    // The dialog follows the job to its end.
    expect(await screen.findByText(/Adding the key to the computer/)).toBeInTheDocument();
    expect(await screen.findByText(/The key is on the computer/, undefined, { timeout: 6000 })).toBeInTheDocument();
  });

  it("says when the deploy job failed", async () => {
    installFakeApi({
      ...routes(),
      "POST /ssh-keys/:id/deploy": () => ({ status: 202, body: { jobId: "j1" } }),
      "GET /jobs/:id": () => ({ status: 200, body: { id: "j1", finished: true, total: 1, counts: { queued: 0, sent: 0, running: 0, succeeded: 0, failed: 1, timed_out: 0, canceled: 0, expired: 0, lost: 0 } } }),
    });
    renderApp("/organizations/o1?tab=ssh-keys");
    const { user, menu } = await open("ops key");
    await user.click(within(menu).getByRole("menuitem", { name: "Add to a computer…" }));
    const dialog = await screen.findByRole("dialog");
    await within(dialog).findByRole("option", { name: /web-1/ });
    await user.selectOptions(within(dialog).getByLabelText("Computer"), "d1");
    await user.type(within(dialog).getByLabelText("Account"), "admin");
    await user.click(within(dialog).getByRole("button", { name: "Add the key" }));
    expect(await screen.findByText(/The key was not added/)).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Open the job" })).toHaveAttribute("href", "/jobs/j1");
  });
});
