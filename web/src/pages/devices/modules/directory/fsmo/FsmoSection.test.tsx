import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../../../../test/fakeApi";
import { renderWithProviders } from "../../../../../test/render";
import { FsmoSection, type DirectoryRoles } from "./FsmoSection";

const ROLES: DirectoryRoles = {
  domain: "corp.test",
  forest: "corp.test",
  multiDomain: true,
  allGlobalCatalog: false,
  complete: true,
  roles: ["schema", "naming", "pdc", "rid", "infrastructure"].map((role) => ({
    role,
    holder: "dc1.corp.test",
    site: "HQ",
    answers: role !== "schema",
  })),
  controllers: [
    { name: "dc1.corp.test", domain: "corp.test", site: "HQ", globalCatalog: true },
    { name: "dc2.corp.test", domain: "corp.test", site: "Branch", globalCatalog: true },
    { name: "dc9.child.corp.test", domain: "child.corp.test", site: "HQ", globalCatalog: false },
  ],
};

function setup(canManage = true) {
  const api = installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: true })),
    "POST /devices/:id/winmod-read/:action": ok({ action: "fsmo_read", takenAt: "2026-12-26T10:00:00Z", stale: false, data: ROLES, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": ok({ jobId: "j", runId: "r1", action: "fsmo_move", status: "queued", expiresAt: "2026-12-26T11:00:00Z" }),
    "GET /winmod/runs/:id": ok({
      runId: "r1", deviceId: "d1", action: "fsmo_move", version: 1, status: "succeeded", finishedAt: "2026-12-26T10:00:00Z",
      ok: true, data: { target: "dc2.corp.test", moved: ["pdc"], before: "PDC emulator: dc1.corp.test", after: "PDC emulator: dc2.corp.test" },
    }),
  });
  renderWithProviders(<FsmoSection deviceId="d1" canManage={canManage} />);
  return api;
}

describe("domain controller roles", () => {
  it("lists the five roles with their holder and whether it answers", async () => {
    setup(false);
    expect(await screen.findByText("PDC emulator")).toBeInTheDocument();
    expect(screen.getByText("Infrastructure master")).toBeInTheDocument();
    expect(screen.getAllByText("dc1.corp.test")).toHaveLength(5);
    expect(screen.getByText(/Does not answer/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Move roles" })).toBeNull();
  });

  it("moves the picked roles after the new holder's name is typed", async () => {
    const api = setup();
    const user = userEvent.setup();
    await user.click(await screen.findByRole("button", { name: "Move roles" }));
    const dialog = screen.getByRole("dialog");
    // A role whose holder does not answer cannot be picked.
    expect(within(dialog).getByRole("checkbox", { name: /Schema master/ })).toBeDisabled();
    await user.click(within(dialog).getByRole("checkbox", { name: /PDC emulator/ }));
    await user.click(within(dialog).getByRole("checkbox", { name: /Infrastructure master/ }));
    // Domain roles stay in the domain, and the holder is no target.
    const options = within(within(dialog).getByRole("combobox")).getAllByRole("option").map((o) => o.textContent);
    expect(options).toEqual(["Choose a controller", "dc2.corp.test (Branch)"]);
    await user.selectOptions(within(dialog).getByRole("combobox"), "dc2.corp.test");
    expect(within(dialog).getByText("PDC emulator: from dc1.corp.test to dc2.corp.test")).toBeInTheDocument();
    expect(within(dialog).getByText(/dc2 is a Global Catalog/)).toBeInTheDocument();
    expect(within(dialog).getByText(/Active Directory account set on the Credentials tab/)).toBeInTheDocument();
    const go = within(dialog).getByRole("button", { name: "Move roles" });
    expect(go).toBeDisabled();
    await user.type(within(dialog).getByLabelText("Type dc2 to confirm"), "dc2");
    await user.click(go);
    expect(await within(dialog).findByText(/Now: PDC emulator: dc2.corp.test/)).toBeInTheDocument();
    const sent = api.calls.find((c) => c.method === "POST" && c.path.endsWith("active_directory.fsmo_move"));
    expect(sent?.body).toEqual({ params: { roles: "pdc,infrastructure", target: "dc2.corp.test" }, confirm: "active_directory.fsmo_move:dc2.corp.test" });
  });
});
