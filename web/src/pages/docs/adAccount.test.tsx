import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const PERMS = ["org.view", "site.view", "doc.view", "doc.manage", "doc.credential_reveal", "ad.manage"] as const;
const ACCOUNT = { id: "c9", username: "CORP\\svc", setAt: "2026-12-01T10:00:00Z", setBy: "ada@example.com", canReveal: true };
const card = (extra: object = {}) => ({ level: "organization", own: null, inherited: null, canManage: true, canTest: true, ...extra });

const routes = () => ({
  ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...PERMS] as never })),
  "GET /organizations/:id": ok(org("o1", "Northwind Traders", { canManageDocumentation: true })),
  "GET /organizations/:id/sites": ok({ items: [] }),
  "GET /organizations/:id/contacts": ok({ items: [] }),
  "GET /organizations/:id/assets": ok({ items: [], total: 0 }),
  "GET /credentials": ok({ items: [] }),
  "GET /credential-references": ok({ items: [] }),
  "GET /organizations/:id/credentials/export-requests": ok({ needsApproval: false, items: [] }),
  "GET /pages": ok({ items: [] }),
  "GET /audit": ok({ items: [] }),
});

describe("the Active Directory card", () => {
  it("sets an account with a write-only password", async () => {
    const user = userEvent.setup();
    const api = installFakeApi({ ...routes(), "GET /ad-account": ok(card()), "PUT /ad-account": ok(card({ own: ACCOUNT })) });
    renderApp("/organizations/o1?tab=credentials");
    expect(await screen.findByText("No Active Directory account")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Set account" }));
    const dialog = await screen.findByRole("dialog", { name: "Set the Active Directory account" });
    const password = within(dialog).getByLabelText(/^Password/);
    expect(password).toHaveAttribute("type", "password");
    await user.type(within(dialog).getByLabelText(/^User name/), "CORP\\svc");
    await user.type(password, "Domain-pw-1");
    api.on("GET /ad-account", ok(card({ own: ACCOUNT })));
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(api.call("PUT /ad-account").body).toEqual({ username: "CORP\\svc", secret: "Domain-pw-1" }));
    expect(api.call("PUT /ad-account").query.get("subject")).toBe("organization:o1");
    expect(await screen.findByText("CORP\\svc")).toBeInTheDocument();
    expect(document.body.textContent).not.toContain("Domain-pw-1");
  });

  it("removes it, and has a controller test it", async () => {
    const user = userEvent.setup();
    const api = installFakeApi({
      ...routes(),
      "GET /ad-account": ok(card({ own: ACCOUNT })),
      "DELETE /ad-account": noContent,
      "POST /ad-account/test": ok({ runId: "r1", deviceId: "d1", controller: "DC1" }),
      "GET /winmod/runs/:id": ok({ runId: "r1", deviceId: "d1", action: "active_directory.account_check", version: 1, status: "failed", finishedAt: "2026-12-01T10:00:00Z", ok: false, failure: { code: "credential_refused", message: "The domain controller refused this user name and password." } }),
    });
    renderApp("/organizations/o1?tab=credentials");
    await user.click(await screen.findByRole("button", { name: "Test on a domain controller" }));
    expect(await screen.findByText("The domain controller refused this user name and password.")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Remove" }));
    await user.click(await screen.findByRole("button", { name: "Remove account" }));
    await waitFor(() => expect(api.callsTo("DELETE /ad-account")).toHaveLength(1));
  });

  it("says at a site that the organization's account applies", async () => {
    installFakeApi({
      ...routes(),
      "GET /sites/:id": ok({ id: "s1", organizationId: "o1", name: "HQ", canManageDocumentation: true, timezone: "UTC" }),
      "GET /ad-account": ok(card({ level: "site", inherited: ACCOUNT, canManage: false, canTest: false })),
    });
    renderApp("/sites/s1?tab=credentials");
    expect(await screen.findByText(/This site has no account of its own/)).toBeInTheDocument();
    expect(screen.getByText("CORP\\svc")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /Set|Replace|Remove|Test/ })).toBeNull();
  });
});
