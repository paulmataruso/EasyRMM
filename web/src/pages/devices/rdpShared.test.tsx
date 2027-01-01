import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { RdpCredential } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../test/fakeApi";
import { device, org } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// The shared level of saved RDP credentials (ADR-0079, slice 4): chosen beside one's own, managed by a site
// administrator under its own heading, and switched on by an organization administrator.

const TECH_PERMS = ["org.view", "site.view", "device.view", "device.remote_desktop", "device.rdp_credentials.save", "device.rdp_credentials.use"] as const;
const TECHNICIAN = sessionView({ isSuperAdmin: false, permissions: [...TECH_PERMS] });
const SITE_ADMIN = sessionView({ isSuperAdmin: false, permissions: [...TECH_PERMS, "device.rdp_credentials.manage_shared"] });
const D1 = device("d1", "FRONT-DESK");
const MINE: RdpCredential = {
  id: "0d3b8a52-6f0e-4a7e-9c0a-0b5f3a1d2e44", deviceId: "d1", scope: "user", label: "My admin", domain: "", username: "me",
  createdAt: "2026-11-01T09:00:00Z", lastUsedAt: null,
};
const SHARED: RdpCredential = {
  id: "7a1c2b3d-0000-4000-8000-000000000001", deviceId: "d1", scope: "device", label: "Local admin", domain: "CORP", username: "shared-admin",
  createdAt: "2026-11-02T09:00:00Z", lastUsedAt: null,
};

const launch = (r: FakeRequest) => ({
  status: 201,
  body: { grantId: "g-rdp", url: "https://mesh.rmm.example.com/.easyrmm/launch?t=rdp-token", expiresAt: "2030-01-01T00:00:00Z", kind: "rdp", deviceId: r.params.id },
});

describe("the shared saved RDP credential", () => {
  it("is offered after the person's own, in the order the server resolves, and the first is chosen", async () => {
    const cand = (c: RdpCredential, scope: string) => ({ id: c.id, level: "device", levelName: "FRONT-DESK", scope, purpose: "guest", label: c.label, domain: c.domain, username: c.username });
    const server = installFakeApi({
      ...baseRoutes(TECHNICIAN),
      "GET /devices/:id": ok(D1),
      "GET /devices/:id/rdp-credentials": ok({ credentials: [MINE, SHARED], sharedEnabled: true, canUseShared: true, canManageShared: false }),
      "GET /devices/:id/saved-accounts/resolve": ok({ candidates: [cand(MINE, "user"), cand(SHARED, "device")] }),
      "POST /devices/:id/remote-sessions": launch,
    });
    renderApp("/devices/d1/remote/rdp");
    expect(await screen.findByRole("combobox", { name: "Account" })).toHaveValue(MINE.id);
    await userEvent.click(screen.getByRole("button", { name: "Connect" }));
    expect((await screen.findByTitle("RDP on FRONT-DESK")).getAttribute("src")).toContain(`rdpcred=${MINE.id}`);
    expect(server.callsTo("POST /devices/:id/remote-sessions").map((c) => c.body)).toEqual([{ kind: "rdp", savedCredential: true }]);
  });

  it("uses the shared one when it is the only account that applies", async () => {
    installFakeApi({
      ...baseRoutes(TECHNICIAN),
      "GET /devices/:id": ok(D1),
      "GET /devices/:id/rdp-credentials": ok({ credentials: [SHARED], sharedEnabled: true, canUseShared: true, canManageShared: false }),
      "GET /devices/:id/saved-accounts/resolve": ok({ candidates: [{ id: SHARED.id, level: "device", levelName: "FRONT-DESK", scope: "device", purpose: "guest", label: "Local admin", domain: "CORP", username: "shared-admin" }] }),
      "POST /devices/:id/remote-sessions": launch,
    });
    renderApp("/devices/d1/remote/rdp");
    await userEvent.click(await screen.findByRole("button", { name: "Connect" }));
    expect((await screen.findByTitle("RDP on FRONT-DESK")).getAttribute("src")).toContain(`rdpcred=${SHARED.id}`);
  });

  it("shows a technician the shared one read-only, with no way to change it", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...baseRoutes(TECHNICIAN),
      "GET /devices/:id": ok(D1),
      "GET /devices/:id/rdp-credentials": ok({ credentials: [SHARED], sharedEnabled: true, canUseShared: true, canManageShared: false }),
      "GET /devices/:id/saved-accounts/resolve": ok({ candidates: [] }),
      "POST /devices/:id/remote-sessions": launch,
    });
    renderApp("/devices/d1/remote/rdp");
    await screen.findByTitle("RDP on FRONT-DESK");
    await user.click(screen.getByRole("button", { name: /Saved credential/ }));
    const dialog = await screen.findByRole("dialog", { name: "Saved RDP credential" });
    const section = within(dialog).getByRole("region", { name: "Shared credential" });
    expect(section).toHaveTextContent("CORP\\shared-admin");
    expect(section).toHaveTextContent("Only an administrator changes it.");
    expect(within(section).queryByRole("button")).not.toBeInTheDocument();
  });

  it("is saved, replaced and deleted by a person who manages it, in its own section", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(SITE_ADMIN),
      "GET /devices/:id": ok(D1),
      "GET /devices/:id/rdp-credentials": ok({ credentials: [SHARED], sharedEnabled: true, canUseShared: true, canManageShared: true }),
      "PUT /devices/:id/rdp-credentials": ok(SHARED),
      "DELETE /devices/:id/rdp-credentials/:cid": () => ({ status: 204, body: null }),
      "GET /devices/:id/saved-accounts/resolve": ok({ candidates: [] }),
      "POST /devices/:id/remote-sessions": launch,
    });
    renderApp("/devices/d1/remote/rdp");
    await screen.findByTitle("RDP on FRONT-DESK");
    await user.click(screen.getByRole("button", { name: /Saved credential/ }));
    const dialog = await screen.findByRole("dialog", { name: "Saved RDP credential" });
    const section = within(dialog).getByRole("region", { name: "Shared credential" });
    await user.type(within(section).getByLabelText(/New password/), "n3w");
    await user.click(within(section).getByRole("button", { name: "Replace the shared credential" }));
    await waitFor(() => expect(server.callsTo("PUT /devices/:id/rdp-credentials")).toHaveLength(1));
    expect(server.call("PUT /devices/:id/rdp-credentials").body).toMatchObject({ scope: "device", username: "shared-admin", password: "n3w" });
    await user.click(within(section).getByRole("button", { name: "Delete the shared credential" }));
    await waitFor(() => expect(server.callsTo("DELETE /devices/:id/rdp-credentials/:cid")).toHaveLength(1));
    expect(server.call("DELETE /devices/:id/rdp-credentials/:cid").params.cid).toBe(SHARED.id);
  });

  it("flags a shared credential nobody has used for 180 days", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...baseRoutes(SITE_ADMIN),
      "GET /devices/:id": ok(D1),
      "GET /devices/:id/rdp-credentials": ok({ credentials: [{ ...SHARED, unused: true }], sharedEnabled: true, canUseShared: true, canManageShared: true }),
      "GET /devices/:id/saved-accounts/resolve": ok({ candidates: [] }),
      "POST /devices/:id/remote-sessions": launch,
    });
    renderApp("/devices/d1/remote/rdp");
    await screen.findByTitle("RDP on FRONT-DESK");
    await user.click(screen.getByRole("button", { name: /Saved credential/ }));
    expect(await screen.findByText("not used for 180 days")).toBeInTheDocument();
  });
});

describe("an organization's Remote access tab", () => {
  const ORG_ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "org.manage", "site.view", "device.view", "device.remote_desktop"] });
  const routes = (enabled: boolean) => ({
    ...baseRoutes(ORG_ADMIN),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /organizations/:id": ok(org("o1", "Northwind Traders")),
    "GET /organizations/:id/sites": ok({ items: [] }),
    "GET /sites": ok({ items: [] }),
    "GET /audit": ok({ items: [] }),
    "GET /patching": ok({ configured: false }),
    "GET /organizations/:id/rdp-credentials-settings": ok({ sharedEnabled: enabled }),
    "GET /wallpaper/organizations/:id": ok({ design: "Default", show: true }),
    "GET /saved-accounts": ok({ accounts: [], sharedEnabled: enabled, canSave: true, canManageShared: enabled, canUseShared: enabled }),
  });

  it("has the shared level off, says so, and turns it on", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(false), "PUT /organizations/:id/rdp-credentials-settings": ok({ sharedEnabled: true }) });
    renderApp("/organizations/o1?tab=remote-access");
    const main = within(await screen.findByRole("main"));
    const box = await main.findByRole("checkbox", { name: /Allow one shared credential per computer/ });
    expect(box).not.toBeChecked();
    expect(main.getByText(/Credentials are personal/)).toBeInTheDocument();
    await user.click(box);
    await waitFor(() => expect(server.call("PUT /organizations/:id/rdp-credentials-settings").body).toEqual({ sharedEnabled: true }));
  });

  it("shows the switch on, and turns it off", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(true), "PUT /organizations/:id/rdp-credentials-settings": ok({ sharedEnabled: false }) });
    renderApp("/organizations/o1?tab=remote-access");
    const main = within(await screen.findByRole("main"));
    const box = await main.findByRole("checkbox", { name: /Allow one shared credential per computer/ });
    expect(box).toBeChecked();
    await user.click(box);
    await waitFor(() => expect(server.call("PUT /organizations/:id/rdp-credentials-settings").body).toEqual({ sharedEnabled: false }));
  });
});
