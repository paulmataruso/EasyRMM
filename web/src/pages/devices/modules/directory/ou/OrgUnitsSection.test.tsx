import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { render } from "@testing-library/react";
import { installFakeApi, ok, type FakeReply } from "../../../../../test/fakeApi";
import { OrgUnitsSection } from "./OrgUnitsSection";
import type { OuDetail } from "./types";

const DOMAIN = "DC=corp,DC=test";
const STAFF = `OU=Staff,${DOMAIN}`;

const unit = (over: Partial<OuDetail> = {}): OuDetail => ({
  dn: STAFF, name: "Staff", parent: DOMAIN, description: "People", protectedFromDelete: true, writable: true, reason: "",
  children: { users: 0, computers: 0, groups: 0, units: 0, other: 0 }, inside: 0, blocksInheritance: false,
  gpos: [{ id: "g1", name: "Staff policy", enabled: true, enforced: false }], ...over,
});

function fake(detail: OuDetail) {
  const data: Record<string, unknown> = {
    ou_tree: { parent: DOMAIN, items: [{ dn: STAFF, name: "Staff", kind: "ou", protectedFromDelete: true, writable: true }] },
    ou_get: detail,
    ou_delete: { done: true },
  };
  return installFakeApi({
    "POST /devices/:id/winmod-read/:action": (req): FakeReply =>
      ok({ action: req.params.action, takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: `r-${req.params.action!.replace("active_directory.", "")}` }),
    "POST /devices/:id/winmod/:action": (req): FakeReply =>
      ok({ jobId: "j", runId: `r-${req.params.action!.replace("active_directory.", "")}`, action: req.params.action, status: "queued", expiresAt: "2026-11-26T11:00:00Z" }),
    "GET /winmod/runs/:id": (req): FakeReply => {
      const action = req.params.id!.replace("r-", "");
      return ok({ runId: req.params.id, deviceId: "d1", action, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: true, data: data[action] });
    },
  } as Parameters<typeof installFakeApi>[0]);
}

function show(canManage: boolean) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  render(
    <QueryClientProvider client={client}>
      <OrgUnitsSection deviceId="d1" canManage={canManage} recycleBin={false} />
    </QueryClientProvider>,
  );
}

describe("organizational units", () => {
  it("shows the selected unit with its counts and linked policies, and no actions without the permission", async () => {
    fake(unit({ inside: 3, children: { users: 2, computers: 1, groups: 0, units: 0, other: 0 } }));
    show(false);
    await userEvent.click(await screen.findByRole("button", { name: "Staff" }));
    expect(await screen.findByText("Staff policy")).toBeInTheDocument();
    expect(screen.getByText(/2 users, 1 computer, 0 groups/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Delete" })).toBeNull();
    expect(screen.queryByRole("button", { name: "New organizational unit" })).toBeNull();
  });

  it("offers no change to a built-in unit", async () => {
    fake(unit({ writable: false, reason: "it is the Domain Controllers organizational unit, or inside it" }));
    show(true);
    await userEvent.click(await screen.findByRole("button", { name: "Staff" }));
    expect(await screen.findByText("Protected")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Delete" })).toBeNull();
    expect(screen.getByRole("button", { name: "New organizational unit" })).toBeDisabled();
  });

  it("will not delete a unit that is not empty, and says how much is inside", async () => {
    fake(unit({ inside: 3 }));
    show(true);
    await userEvent.click(await screen.findByRole("button", { name: "Staff" }));
    await userEvent.click(await screen.findByRole("button", { name: "Delete" }));
    expect(screen.getByText(/3 objects are inside it/)).toBeInTheDocument();
    expect(screen.getAllByRole("button", { name: "Delete" }).at(-1)).toBeDisabled();
  });

  it("deletes a protected empty unit only after protection is ticked off and the name typed", async () => {
    const api = fake(unit());
    show(true);
    await userEvent.click(await screen.findByRole("button", { name: "Staff" }));
    await userEvent.click(await screen.findByRole("button", { name: "Delete" }));
    const confirm = () => screen.getAllByRole("button", { name: "Delete" }).at(-1)!;
    await userEvent.type(screen.getByLabelText("Type Staff to confirm"), "Staff");
    expect(confirm()).toBeDisabled();
    await userEvent.click(screen.getByLabelText(/Turn protection off and delete it/));
    await userEvent.click(confirm());
    expect(await screen.findByText(/The organizational unit was deleted/)).toBeInTheDocument();
    const sent = api.calls.find((c) => c.path.endsWith("/winmod/active_directory.ou_delete"));
    expect(sent?.body).toEqual({ params: { dn: STAFF, removeProtection: true }, confirm: `active_directory.ou_delete:${STAFF}` });
  });
});
