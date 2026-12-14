import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { ScheduledTask, TargetCounts } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../test/fakeApi";
import { org, script, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// ADR-0064, Targets: a scheduled script task keeps a tag or group and finds its devices again at each run. A task whose
// selection grew past the number confirmed is held; saving it with the new number releases it.

const ADMIN = sessionView({ isSuperAdmin: true });

const TASK: ScheduledTask = {
  id: "t1",
  organizationId: "o1",
  organizationName: "Northwind Traders",
  siteId: null,
  siteName: "",
  name: "Kiosk clean-up",
  schedule: { kind: "daily", at: "03:00" },
  stepKind: "script",
  step: {},
  scriptId: "sc1",
  scriptName: "Clean up",
  scriptSha256: "a".repeat(64),
  scriptChanged: false,
  scriptCurrentSha256: "",
  scriptMissing: false,
  scriptArgs: [],
  targets: { deviceIds: [], selection: { kind: "tag", id: "o1", tag: "kiosk" }, confirmed: 2 },
  timezone: "UTC",
  missedRunRule: "skip",
  waitHours: 24,
  windowId: null,
  windowName: "",
  staggerMinutes: 0,
  onlyIfOnline: false,
  ownerId: "u-alex",
  ownerEmail: "alex@example.com",
  needsApproval: false,
  approved: true,
  approvedAt: null,
  approvedByEmail: "",
  state: "active",
  nextRunAt: "2026-12-05T03:00:00Z",
  lastRunAt: null,
  createdAt: "2026-11-01T10:00:00Z",
  updatedAt: "2026-11-01T10:00:00Z",
  canEdit: true,
};

const COUNTS: TargetCounts = { kind: "tag", id: "o1", tag: "kiosk", label: "Tag kiosk in Northwind Traders", selected: 3, willRun: 3, leftOut: [], summary: "3 devices: all will run it." };

describe("a scheduled task with a tag", () => {
  it("says it is held when the tag grew, and saves with the new number typed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
      "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
      "GET /organizations/:id/maintenance-windows": ok({ windows: [] }),
      "GET /scheduled-tasks": ok({ items: [TASK] }),
      "GET /scripts": ok({ items: [script("sc1", "Clean up")] }),
      "GET /script-categories": ok({ items: [] }),
      "POST /job-targets/preview": ok(COUNTS),
      "PATCH /scheduled-tasks/:id": (r: FakeRequest) => ok({ ...TASK, ...(r.body as object) }),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/scheduled");
    const row = (await screen.findByText("Kiosk clean-up")).closest("tr") as HTMLElement;
    await user.click(within(row).getByRole("button", { name: "Edit Kiosk clean-up" }));
    const dialog = await screen.findByRole("dialog", { name: "Edit Kiosk clean-up" });
    expect(within(dialog).getByLabelText("Devices")).toHaveValue("tag");
    expect(within(dialog).getByLabelText("Tag")).toHaveValue("kiosk");
    await within(dialog).findByText(/The task was saved for 2; runs are held until you save it with the new number\./);
    expect(server.call("POST /job-targets/preview").body).toEqual({ selection: { kind: "tag", id: "o1", tag: "kiosk" }, purpose: "script", scriptId: "sc1" });

    await user.type(within(dialog).getByLabelText(/Type 3, the number of devices/), "3");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PATCH /scheduled-tasks/:id")).toHaveLength(1));
    expect(server.call("PATCH /scheduled-tasks/:id").body).toMatchObject({ selection: { kind: "tag", id: "o1", tag: "kiosk" }, confirmCount: 3 });
  });
});
