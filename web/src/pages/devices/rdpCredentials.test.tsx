import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { RdpCredential } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView, type FakeRequest } from "../../test/fakeApi";
import { device } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const TECHNICIAN = sessionView({
  isSuperAdmin: false,
  permissions: ["org.view", "site.view", "device.view", "device.remote_desktop", "device.rdp_credentials.save", "device.terminal", "device.files"],
});
const D1 = device("d1", "FRONT-DESK");
const SAVED: RdpCredential = {
  id: "0d3b8a52-6f0e-4a7e-9c0a-0b5f3a1d2e44", deviceId: "d1", scope: "user", label: "Server admin", domain: "CORP", username: "svc-admin",
  createdAt: "2026-11-01T09:00:00Z", lastUsedAt: null,
};
const candidate = (id: string, level: string, levelName: string) => ({ id, level, levelName, scope: "shared", purpose: "guest", label: "Default admin", domain: "CORP", username: "svc-admin" });

const launch = (r: FakeRequest) => ({
  status: 201,
  body: { grantId: "g-rdp", url: "https://mesh.rmm.example.com/.easyrmm/launch?t=rdp-token", expiresAt: "2030-01-01T00:00:00Z", kind: "rdp", deviceId: r.params.id },
});
const NONE = ok({ candidates: [] });

// A Windows computer's remote desktop (ADR-0079, ADR-0126): with saved accounts that apply it asks which one first, or to
// type one; with none the session opens and its own sign-in form is the prompt.
describe("saved RDP credentials in the remote desktop", () => {
  it("opens as before when no account applies, with no choice to make", async () => {
    const server = installFakeApi({
      ...baseRoutes(TECHNICIAN), "GET /devices/:id": ok(D1), "GET /devices/:id/rdp-credentials": ok({ credentials: [] }), "GET /devices/:id/saved-accounts/resolve": NONE, "POST /devices/:id/remote-sessions": launch,
    });
    renderApp("/devices/d1/remote/rdp");
    const frame = await screen.findByTitle("RDP on FRONT-DESK");
    expect(frame).toHaveAttribute("src", "https://mesh.rmm.example.com/.easyrmm/launch?t=rdp-token");
    expect(server.callsTo("POST /devices/:id/remote-sessions").map((c) => c.body)).toEqual([{ kind: "rdp" }]);
    expect(server.call("GET /devices/:id/saved-accounts/resolve").query.get("purpose")).toBe("guest");
    expect(screen.queryByRole("form", { name: "How to sign in" })).toBeNull();
  });

  it("opens as before when what applies cannot be read", async () => {
    installFakeApi({
      ...baseRoutes(TECHNICIAN), "GET /devices/:id": ok(D1), "GET /devices/:id/rdp-credentials": ok({ credentials: [] }), "GET /devices/:id/saved-accounts/resolve": fail(500, "internal", "Something went wrong."), "POST /devices/:id/remote-sessions": launch,
    });
    renderApp("/devices/d1/remote/rdp");
    expect(await screen.findByTitle("RDP on FRONT-DESK")).toBeInTheDocument();
  });

  const SITE_DEFAULT = "aaaaaaaa-1111-4111-8111-111111111111";
  const SITE_OTHER = "bbbbbbbb-1111-4111-8111-111111111111";
  const chooserRoutes = (candidates: object[]) => ({
    ...baseRoutes(TECHNICIAN), "GET /devices/:id": ok(D1), "GET /devices/:id/rdp-credentials": ok({ credentials: [] }),
    "GET /devices/:id/saved-accounts/resolve": ok({ candidates }),
    "POST /devices/:id/remote-sessions": launch,
  });
  const two = () => [
    { ...candidate(SITE_DEFAULT, "site", "HQ"), label: "Server admin", isDefault: true },
    { ...candidate(SITE_OTHER, "organization", "Northwind"), label: "Backup admin" },
  ];

  it("asks which account first, with the default chosen, and signs in with its id, never a password", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(chooserRoutes(two()));
    renderApp("/devices/d1/remote/rdp");
    const form = await screen.findByRole("form", { name: "How to sign in" });
    const select = within(form).getByRole("combobox", { name: "Account" });
    expect(select).toHaveValue(SITE_DEFAULT);
    expect(within(form).getAllByRole("option").map((o) => o.textContent)).toEqual([
      "Server admin · CORP\\svc-admin · site HQ, shared, default",
      "Backup admin · CORP\\svc-admin · organization Northwind, shared",
      "Type an account",
    ]);
    expect(server.callsTo("POST /devices/:id/remote-sessions")).toHaveLength(0);
    await user.click(within(form).getByRole("button", { name: "Connect" }));
    const frame = await screen.findByTitle("RDP on FRONT-DESK");
    expect(new URL(frame.getAttribute("src")!).searchParams.get("rdpcred")).toBe(SITE_DEFAULT);
    expect(server.callsTo("POST /devices/:id/remote-sessions").map((c) => c.body)).toEqual([{ kind: "rdp", savedCredential: true }]);
    // A reconnect is a new session: it asks again.
    await user.click(screen.getByRole("button", { name: /Reconnect/ }));
    expect(await screen.findByRole("form", { name: "How to sign in" })).toBeInTheDocument();
  });

  it("opens with no saved account when the person chooses to type one", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(chooserRoutes(two()));
    renderApp("/devices/d1/remote/rdp");
    await user.selectOptions(await screen.findByRole("combobox", { name: "Account" }), "Type an account");
    expect(screen.getByText("The session opens and asks for the user name and password.")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Connect" }));
    const frame = await screen.findByTitle("RDP on FRONT-DESK");
    expect(frame.getAttribute("src")).not.toContain("rdpcred");
    expect(server.callsTo("POST /devices/:id/remote-sessions").map((c) => c.body)).toEqual([{ kind: "rdp" }]);
  });

  it("starts from the account last used here when no default comes first", async () => {
    const user = userEvent.setup();
    const own = [
      { ...candidate(SITE_DEFAULT, "device", "FRONT-DESK"), label: "Mine", scope: "user" },
      { ...candidate(SITE_OTHER, "device", "FRONT-DESK"), label: "Shared one", scope: "device" },
    ];
    installFakeApi(chooserRoutes(own));
    const first = renderApp("/devices/d1/remote/rdp");
    const select = await screen.findByRole("combobox", { name: "Account" });
    expect(select).toHaveValue(SITE_DEFAULT);
    await user.selectOptions(select, SITE_OTHER);
    await user.click(screen.getByRole("button", { name: "Connect" }));
    await screen.findByTitle("RDP on FRONT-DESK");
    // Only the id is kept, in this browser.
    expect(Object.values({ ...window.localStorage })).toEqual([SITE_OTHER]);
    first.unmount();
    renderApp("/devices/d1/remote/rdp");
    expect(await screen.findByRole("combobox", { name: "Account" })).toHaveValue(SITE_OTHER);
  });

  it("asks for the second factor when the server wants it, then opens the session with the chosen account", async () => {
    const user = userEvent.setup();
    let n = 0;
    const server = installFakeApi({
      ...chooserRoutes(two()),
      "POST /devices/:id/remote-sessions": (r: FakeRequest) =>
        ++n === 1 ? fail(401, "step_up_required", "Confirm it is you with your authenticator app or security key to continue.") : launch(r),
      "GET /auth/step-up": ok({ validUntil: null, methods: ["totp"] }),
      "POST /auth/step-up/totp": ok({ validUntil: null, methods: ["totp"] }),
    });
    renderApp("/devices/d1/remote/rdp");
    await user.click(await screen.findByRole("button", { name: "Connect" }));
    const gate = await screen.findByRole("dialog", { name: "Confirm it is you" });
    await user.type(within(gate).getByLabelText(/Code from your authenticator app/), "123456");
    await user.click(within(gate).getByRole("button", { name: "Confirm" }));
    const frame = await screen.findByTitle("RDP on FRONT-DESK");
    expect(frame.getAttribute("src")).toContain(`rdpcred=${SITE_DEFAULT}`);
    expect(server.callsTo("POST /devices/:id/remote-sessions")).toHaveLength(2);
  });

  it("saves a credential on request, empties the password field and connects with it", async () => {
    const user = userEvent.setup();
    const saved: { current: RdpCredential[] } = { current: [] };
    const server = installFakeApi({
      ...baseRoutes(TECHNICIAN),
      "GET /devices/:id": ok(D1),
      "GET /devices/:id/rdp-credentials": () => ok({ credentials: saved.current }),
      "GET /devices/:id/saved-accounts/resolve": () => ok({ candidates: saved.current.map((c) => ({ ...candidate(c.id, "device", "FRONT-DESK"), scope: "user" })) }),
      "PUT /devices/:id/rdp-credentials": (r) => {
        const body = r.body as { label: string; domain: string; username: string };
        saved.current = [{ ...SAVED, label: body.label || body.username, domain: body.domain, username: body.username }];
        return ok(saved.current[0]);
      },
      "POST /devices/:id/remote-sessions": launch,
    });
    renderApp("/devices/d1/remote/rdp");
    await screen.findByTitle("RDP on FRONT-DESK");
    await user.click(screen.getByRole("button", { name: /Saved credential/ }));
    const dialog = await screen.findByRole("dialog", { name: "Saved RDP credential" });
    expect(within(dialog).queryByRole("button", { name: "Delete" })).not.toBeInTheDocument();
    await user.type(within(dialog).getByLabelText("Domain"), "CORP");
    await user.type(within(dialog).getByLabelText(/User name/), "svc-admin");
    const password = within(dialog).getByLabelText(/^Password/);
    expect(password).toHaveAttribute("type", "password");
    await user.type(password, "s3cret!");
    await user.click(within(dialog).getByRole("button", { name: "Save and connect" }));
    await waitFor(() => expect(server.callsTo("PUT /devices/:id/rdp-credentials")).toHaveLength(1));
    expect(server.callsTo("PUT /devices/:id/rdp-credentials")[0]!.body).toEqual({ label: "", domain: "CORP", username: "svc-admin", password: "s3cret!" });
    await waitFor(() => expect(server.callsTo("POST /devices/:id/remote-sessions").map((c) => c.body)).toContainEqual({ kind: "rdp", savedCredential: true }));
    // The page keeps no password and never displays one.
    expect(document.body).not.toHaveTextContent("s3cret!");
    expect(Array.from(document.querySelectorAll("input")).every((i) => i.value !== "s3cret!")).toBe(true);
  });

  it("replaces and deletes the saved credential", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(TECHNICIAN),
      "GET /devices/:id": ok(D1),
      "GET /devices/:id/rdp-credentials": ok({ credentials: [SAVED] }),
      "GET /devices/:id/saved-accounts/resolve": ok({ candidates: [{ ...candidate(SAVED.id, "device", "FRONT-DESK"), scope: "user" }] }),
      "PUT /devices/:id/rdp-credentials": ok(SAVED),
      "DELETE /devices/:id/rdp-credentials/:cid": () => ({ status: 204, body: null }),
      "POST /devices/:id/remote-sessions": launch,
    });
    renderApp("/devices/d1/remote/rdp");
    await user.click(await screen.findByRole("button", { name: "Connect" }));
    await screen.findByTitle("RDP on FRONT-DESK");
    await user.click(screen.getByRole("button", { name: /Saved credential/ }));
    const dialog = await screen.findByRole("dialog", { name: "Saved RDP credential" });
    expect(within(dialog).getByText("CORP\\svc-admin")).toBeInTheDocument();
    // The form starts from the account, never the password.
    expect(within(dialog).getByLabelText(/User name/)).toHaveValue("svc-admin");
    expect(within(dialog).getByLabelText(/New password/)).toHaveValue("");
    await user.type(within(dialog).getByLabelText(/New password/), "n3w");
    await user.click(within(dialog).getByRole("button", { name: "Replace and connect" }));
    await waitFor(() => expect(server.callsTo("PUT /devices/:id/rdp-credentials")).toHaveLength(1));
    await screen.findByTitle("RDP on FRONT-DESK");
    await user.click(screen.getByRole("button", { name: /Saved credential/ }));
    await user.click(await screen.findByRole("button", { name: "Delete" }));
    await waitFor(() => expect(server.callsTo("DELETE /devices/:id/rdp-credentials/:cid")).toHaveLength(1));
    expect(server.callsTo("DELETE /devices/:id/rdp-credentials/:cid")[0]!.params.cid).toBe(SAVED.id);
  });

  it("shows why a save was refused", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...baseRoutes(TECHNICIAN),
      "GET /devices/:id": ok(D1),
      "GET /devices/:id/rdp-credentials": ok({ credentials: [] }),
      "GET /devices/:id/saved-accounts/resolve": NONE,
      "PUT /devices/:id/rdp-credentials": fail(403, "forbidden", "You do not have permission to do that."),
      "POST /devices/:id/remote-sessions": launch,
    });
    renderApp("/devices/d1/remote/rdp");
    await screen.findByTitle("RDP on FRONT-DESK");
    await user.click(screen.getByRole("button", { name: /Saved credential/ }));
    const dialog = await screen.findByRole("dialog", { name: "Saved RDP credential" });
    await user.type(within(dialog).getByLabelText(/User name/), "svc-admin");
    await user.type(within(dialog).getByLabelText(/^Password/), "x");
    await user.click(within(dialog).getByRole("button", { name: "Save and connect" }));
    expect(await within(dialog).findByText("You do not have permission to do that.")).toBeInTheDocument();
  });

  it("offers nothing to save on other session types, and asks nothing about accounts", async () => {
    const server = installFakeApi({ ...baseRoutes(TECHNICIAN), "GET /devices/:id": ok(D1), "POST /devices/:id/remote-sessions": launch });
    renderApp("/devices/d1/remote/terminal");
    await screen.findByTitle("Terminal on FRONT-DESK");
    expect(screen.queryByRole("button", { name: /Saved credential/ })).not.toBeInTheDocument();
    expect(server.callsTo("GET /devices/:id/saved-accounts/resolve")).toHaveLength(0);
  });
});
