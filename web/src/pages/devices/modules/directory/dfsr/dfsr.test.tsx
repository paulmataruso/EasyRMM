import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it } from "vitest";
import { installFakeApi, baseRoutes, ok, sessionView, type FakeReply } from "../../../../../test/fakeApi";
import type { Permission } from "../../../../../api/types";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { DfsrSection, type SysvolHealth } from "./DfsrSection";

const DC = device("d1", "DC1", { platform: "windows" });
const row = (over: Partial<SysvolHealth["controllers"][number]>): SysvolHealth["controllers"][number] => ({
  name: "dc1.corp.test", self: true, sysvolShared: true, netlogonShared: true, state: 4, events: [], backlogTo: null, backlogFrom: null,
  notRead: "", ...over,
});
const HEALTHY: SysvolHealth = {
  controller: "dc1.corp.test", domain: "corp.test", migration: "eliminated", paused: false, notListed: 0,
  controllers: [
    row({}),
    row({ name: "dc2.corp.test", self: false, state: null, events: null, notRead: "Its replication state could not be read from this controller." }),
  ],
};
const BROKEN: SysvolHealth = {
  controller: "dc1.corp.test", domain: "corp.test", migration: "redirected", paused: true, notListed: 0,
  controllers: [
    row({ state: 3, events: [{ id: 2213, at: "2026-11-26T05:00:00Z", message: "The DFS Replication service stopped replication on volume C:." }] }),
    row({ name: "dc2.corp.test", self: false, sysvolShared: false, netlogonShared: null, state: 5, backlogTo: 12, backlogFrom: 0 }),
  ],
};

function show(health: SysvolHealth, permissions: Permission[] = ["ad.view", "ad.manage"]) {
  const api = installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions })),
    "POST /devices/:id/winmod-read/:action": ok({ action: "x", takenAt: "2026-11-26T10:00:00Z", stale: false, data: health, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": ok({ jobId: "j", runId: "r1", action: "x", status: "queued", expiresAt: "2026-11-26T11:00:00Z" }),
    "GET /winmod/runs/:id": (): FakeReply =>
      ok({ runId: "r1", deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: true, data: { done: true } }),
  });
  renderWithProviders(<DfsrSection device={DC} />);
  return api;
}

describe("SYSVOL replication", () => {
  it("shows a healthy controller and says what could not be read from another", async () => {
    show(HEALTHY);
    expect(await screen.findByText("Normal")).toBeInTheDocument();
    expect(screen.getByText("Could not read")).toBeInTheDocument();
    expect(screen.getByText(/open this view on each controller/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Resume replication" })).not.toBeInTheDocument();
  });

  it("warns about the old service and missing shares, and resumes after the computer's name is typed", async () => {
    const api = show(BROKEN);
    const user = userEvent.setup();
    expect(await screen.findByText("The old File Replication Service is still in use")).toBeInTheDocument();
    expect(screen.getByText("SYSVOL not shared")).toBeInTheDocument();
    expect(screen.getByText("12 to send, 0 to receive")).toBeInTheDocument();
    expect(screen.getByText("Paused")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Resume replication" }));
    const dialog = await screen.findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox"), "DC1");
    await user.click(within(dialog).getByRole("button", { name: "Resume" }));
    expect(await within(dialog).findByText(/Replication was resumed/)).toBeInTheDocument();
    const sent = api.calls.find((c) => c.path.endsWith("/winmod/active_directory.sysvol_resume"));
    expect(sent?.body).toEqual({ params: { device: "DC1" }, confirm: "active_directory.sysvol_resume:DC1" });
  });

  it("offers no resume to someone who may not manage the directory", async () => {
    show(BROKEN, ["ad.view"]);
    await screen.findByText("Paused");
    expect(screen.queryByRole("button", { name: "Resume replication" })).not.toBeInTheDocument();
  });
});
