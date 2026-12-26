import { describe, expect, it } from "vitest";
import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { installFakeApi, ok, type FakeReply } from "../../../../../test/fakeApi";
import { GmsaSection } from "./GmsaSection";
import type { GmsaList } from "./types";

const PC = { id: "S-1-5-21-1-2-3-1107", name: "PC1", kind: "computer" };
const account = {
  id: "S-1-5-21-1-2-3-1200", name: "web-svc", dnsName: "web-svc.corp.test", enabled: true, container: "CN=Managed Service Accounts,DC=corp,DC=test",
  createdAt: "2026-12-01T00:00:00Z", intervalDays: 30, spns: ["HTTP/web-svc.corp.test"], allowed: [PC], protection: "none" as const, reason: "",
};
const LIST: GmsaList = {
  key: { state: "ready", effectiveAt: "2026-12-01T00:00:00Z", usableAt: "2026-12-01T10:00:00Z" },
  items: [account, { ...account, id: "S-1-5-21-1-2-3-1201", name: "adm-svc", protection: "protected", reason: "it is, or is inside, a privileged group" }],
  more: false,
};

/** A controller that answers the list and takes any change. */
function show(list: GmsaList, canManage = true) {
  const api = installFakeApi({
    "POST /devices/:id/winmod-read/:action": ok({ action: "gmsa_list", takenAt: "2026-12-26T10:00:00Z", stale: false, data: list, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": (req): FakeReply => ok({ jobId: "j", runId: `r-${req.params.action!}`, action: req.params.action, status: "queued", expiresAt: "2026-12-26T11:00:00Z" }),
    "GET /winmod/runs/:id": ok({ runId: "r", deviceId: "d1", version: 1, status: "succeeded", finishedAt: "2026-12-26T10:00:00Z", ok: true, data: { items: [{ id: "S-1-5-21-1-2-3-1300", name: "Web servers" }] } }),
  });
  render(
    <QueryClientProvider client={new QueryClient()}>
      <GmsaSection deviceId="d1" domain="corp.test" forest="corp.test" canManage={canManage} />
    </QueryClientProvider>,
  );
  return api;
}
const sent = (api: ReturnType<typeof installFakeApi>, action: string) =>
  api.calls.find((c) => c.method === "POST" && c.path.endsWith(`/winmod/active_directory.${action}`))?.body as { params: Record<string, unknown>; confirm?: string } | undefined;

describe("Service accounts", () => {
  it("lists the accounts and offers nothing on a protected one", async () => {
    show(LIST);
    expect(await screen.findByText("web-svc")).toBeInTheDocument();
    expect(screen.getByText("KDS root key ready")).toBeInTheDocument();
    expect(screen.getByText("Protected")).toBeInTheDocument();
    expect(screen.getAllByRole("button", { name: "Delete" })).toHaveLength(1);
    expect(screen.queryByRole("button", { name: "Create key" })).toBeNull();
  });

  it("offers no change without the permission to manage", async () => {
    show(LIST, false);
    await screen.findByText("web-svc");
    expect(screen.queryByRole("button")).toBeNull();
  });

  it("offers the key only when there is none, and creates it after the forest's name is typed", async () => {
    const api = show({ key: { state: "none", effectiveAt: null, usableAt: null }, items: [], more: false });
    await userEvent.click(await screen.findByRole("button", { name: "Create key" }));
    expect(screen.queryByRole("button", { name: "Create service account" })).toBeNull();
    const buttons = () => screen.getAllByRole("button", { name: "Create key" }).at(-1)!;
    expect(buttons()).toBeDisabled();
    await userEvent.type(screen.getByLabelText("Type corp.test to confirm"), "corp.test");
    await userEvent.click(buttons());
    expect(sent(api, "gmsa_kds_create")).toEqual({ params: { forest: "corp.test" }, confirm: "active_directory.gmsa_kds_create:corp.test" });
  });

  it("creates an account for a chosen group in the default container", async () => {
    const api = show({ ...LIST, items: [] });
    await userEvent.click(await screen.findByRole("button", { name: "Create service account" }));
    await userEvent.type(screen.getByLabelText("Name (up to 15 characters)"), "sql-svc");
    await userEvent.selectOptions(screen.getByLabelText("What to find"), "group");
    await userEvent.click(screen.getByRole("button", { name: "Find" }));
    await userEvent.click(await screen.findByRole("button", { name: "Add Web servers" }));
    await userEvent.click(screen.getByRole("button", { name: "Create account" }));
    expect(sent(api, "gmsa_create")).toEqual({
      params: { name: "sql-svc", allowed: "S-1-5-21-1-2-3-1300", intervalDays: 30 },
      confirm: "active_directory.gmsa_create:sql-svc",
    });
  });

  it("sends only what was changed, after the name is typed", async () => {
    const api = show(LIST);
    await userEvent.click(await screen.findByRole("button", { name: "Change" }));
    const save = screen.getByRole("button", { name: "Save changes" });
    await userEvent.type(screen.getByLabelText("Type web-svc to confirm"), "web-svc");
    expect(save).toBeDisabled();
    await userEvent.clear(screen.getByLabelText(/^Service principal names/));
    await userEvent.click(save);
    expect(sent(api, "gmsa_update")).toEqual({ params: { id: account.id, spns: "" }, confirm: `active_directory.gmsa_update:${account.id}` });
  });
});
