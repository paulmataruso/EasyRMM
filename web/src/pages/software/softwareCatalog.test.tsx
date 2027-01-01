import { describe, expect, it } from "vitest";
import { screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { CatalogEntry, SoftwarePolicy } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const MANAGER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "software.view", "software.manage"] });

const ENTRY: CatalogEntry = {
  id: "11111111-1111-4111-8111-111111111111",
  organizationId: "22222222-2222-4222-8222-222222222222",
  name: "jq",
  identifier: "jq",
  source: "apt",
  versionConstraint: "",
  installCommand: "",
  uninstallCommand: "",
  notes: "JSON tool",
  enabled: true,
  createdAt: "2026-11-28T10:00:00Z",
  updatedAt: "2026-11-28T10:00:00Z",
};

const POLICY: SoftwarePolicy = {
  id: "33333333-3333-4333-8333-333333333333",
  organizationId: ENTRY.organizationId,
  catalogEntryId: ENTRY.id,
  entryName: "jq",
  identifier: "jq",
  source: "apt",
  entryEnabled: true,
  scope: "org",
  siteId: null,
  siteName: "",
  groupId: null,
  groupName: "",
  action: "install",
  enabled: true,
  autoInstall: false,
  lastAppliedAt: null,
  lastAppliedDevices: null,
};

function routes(session = MANAGER, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    "GET /software/catalog": ok({ items: [ENTRY] }),
    "GET /software/policies": ok({ items: [POLICY] }),
    "GET /software/autoinstall": ok({ items: [] }),
    "GET /organizations": ok({ items: [org(ENTRY.organizationId, "Acme")] }),
    "GET /organizations/:id": ok(org(ENTRY.organizationId, "Acme")),
    "GET /organizations/:id/sites": ok({ items: [] }),
    "GET /sites": ok({ items: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("software catalog", () => {
  it("lists packages and switches one off", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(MANAGER, { "PUT /software/catalog/:id": ok({ ...ENTRY, enabled: false }) }));
    renderApp("/software");
    expect(await screen.findByText("JSON tool")).toBeInTheDocument();
    await user.click(screen.getByRole("checkbox", { name: "Enabled: jq" }));
    await waitFor(() => expect(server.callsTo("PUT /software/catalog/:id")).toHaveLength(1));
    expect(server.call("PUT /software/catalog/:id").body).toMatchObject({ enabled: false, identifier: "jq", source: "apt" });
  });

  it("applies a policy and links to its job", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(MANAGER, { "POST /software/policies/:id/apply": ok({ devices: 2, compliant: 1, jobs: [{ jobId: "44444444-4444-4444-8444-444444444444", action: "install", devices: 2 }] }) }),
    );
    renderApp(`/organizations/${ENTRY.organizationId}?tab=software`);
    await user.click(await screen.findByRole("button", { name: "Apply jq Install now" }));
    await waitFor(() => expect(server.callsTo("POST /software/policies/:id/apply")).toHaveLength(1));
    expect(await screen.findByRole("link", { name: "Install on 2 devices" })).toBeInTheDocument();
  });

  it("is not in the menu without software.manage", async () => {
    installFakeApi(routes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "software.view"] })));
    renderApp("/software");
    expect(await screen.findByText(/need permission to manage software/)).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "Software" })).not.toBeInTheDocument();
  });
});
