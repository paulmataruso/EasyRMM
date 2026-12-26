import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeReply } from "../../../../../test/fakeApi";
import { render } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { RecycleBinSection, type DeletedPage } from "./RecycleBinSection";

const OBJ: DeletedPage["items"][number] = {
  id: "1b4f2a30-1111-4c22-9d33-0123456789ab", name: "Sam Sample", sam: "ssample", type: "user",
  parent: "OU=Staff,DC=corp,DC=test", parentDeleted: false, deletedAt: "2026-11-26T10:00:00Z",
};
const PAGE: DeletedPage = { enabled: true, forest: "corp.test", lifetimeDays: 180, items: [OBJ], next: null, scanned: 1 };

function controller(page: DeletedPage, refuse: Record<string, { code: string; message: string }> = {}) {
  const data: Record<string, unknown> = {
    recyclebin_list: page,
    recyclebin_restore: { id: OBJ.id, name: OBJ.name, sam: OBJ.sam, type: "user", restoredTo: OBJ.parent },
    recyclebin_enable: { done: true },
    ou_tree: { parent: "DC=corp,DC=test", items: [] },
  };
  return installFakeApi({
    ...baseRoutes(sessionView()),
    "POST /devices/:id/winmod-read/:action": (req): FakeReply =>
      ok({ action: req.params.action, takenAt: "2026-11-26T10:00:00Z", stale: false, data: page, refreshing: false, offline: false, runId: null }),
    "POST /devices/:id/winmod/:action": (req): FakeReply =>
      ok({ jobId: "j", runId: `r-${req.params.action!.replace("active_directory.", "")}`, action: req.params.action, status: "queued", expiresAt: "2026-11-26T11:00:00Z" }),
    "GET /winmod/runs/:id": (req): FakeReply => {
      const action = req.params.id!.replace("r-", "");
      const base = { runId: req.params.id, deviceId: "d1", action, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z" };
      return refuse[action] ? ok({ ...base, ok: false, failure: refuse[action] }) : ok({ ...base, ok: true, data: data[action] });
    },
  } as Parameters<typeof installFakeApi>[0]);
}

const show = (canManage = true) =>
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <RecycleBinSection deviceId="d1" canManage={canManage} />
    </QueryClientProvider>,
  );

const sentTo = (api: ReturnType<typeof installFakeApi>, action: string) =>
  api.callsTo("POST /devices/:id/winmod/:action").find((c) => c.params.action === `active_directory.${action}`);

describe("the Recycle Bin section", () => {
  it("explains a Recycle Bin that is off and turns it on only after the forest's name is typed", async () => {
    const api = controller({ ...PAGE, enabled: false, items: [] });
    show();
    await userEvent.click(await screen.findByRole("button", { name: "Turn on the Recycle Bin" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/can never be turned off again/)).toBeInTheDocument();
    const go = within(dialog).getByRole("button", { name: "Turn on" });
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Type corp.test to confirm/), "corp.test");
    await userEvent.click(go);
    await within(dialog).findByText(/The Recycle Bin is on/);
    expect(sentTo(api, "recyclebin_enable")!.body).toEqual({ params: { forest: "corp.test" }, confirm: "active_directory.recyclebin_enable:corp.test" });
  });

  it("offers nothing to change to someone who may not manage", async () => {
    controller(PAGE);
    show(false);
    await screen.findByText("Sam Sample");
    expect(screen.queryByRole("button", { name: "Restore" })).toBeNull();
  });

  it("restores a deleted object to where it was", async () => {
    const api = controller(PAGE);
    show();
    await userEvent.click(await screen.findByRole("button", { name: "Restore" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText(/to confirm/), "Sam Sample");
    await userEvent.click(within(dialog).getByRole("button", { name: "Restore" }));
    await within(dialog).findByText(/Restored to OU=Staff/);
    expect(sentTo(api, "recyclebin_restore")!.body).toEqual({ params: { id: OBJ.id }, confirm: `active_directory.recyclebin_restore:${OBJ.id}` });
  });

  it("makes another place be chosen when the parent is deleted too", async () => {
    controller({ ...PAGE, items: [{ ...OBJ, parentDeleted: true }] });
    show();
    await screen.findByText("Deleted too");
    await userEvent.click(screen.getByRole("button", { name: "Restore" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/Restore that organizational unit first/)).toBeInTheDocument();
    expect(within(dialog).getByRole("option", { name: "Where it was" })).toBeDisabled();
  });

  it("asks for the second confirmation when the controller sees a service account", async () => {
    controller(PAGE, { recyclebin_restore: { code: "service_account_confirmation_required", message: "This looks like a service account." } });
    show();
    await userEvent.click(await screen.findByRole("button", { name: "Restore" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText(/Type Sam Sample to confirm/), "Sam Sample");
    await userEvent.click(within(dialog).getByRole("button", { name: "Restore" }));
    await within(dialog).findByLabelText(/service-account:ssample/);
  });
});
