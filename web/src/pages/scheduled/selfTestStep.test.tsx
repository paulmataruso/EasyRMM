import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { ScheduledTask } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../test/fakeApi";
import { org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// A schedule for drive self-tests (ADR-0065, slice 7): a scheduled task with the step "Test the drives".

const ADMIN = sessionView({ isSuperAdmin: true });

const task = (extra: Partial<ScheduledTask> = {}): ScheduledTask => ({
  id: "t1",
  organizationId: "o1",
  organizationName: "Northwind Traders",
  siteId: null,
  siteName: "",
  name: "Monthly drive test",
  schedule: { kind: "monthly", at: "02:00", dayOfMonth: 1 },
  stepKind: "selftest",
  step: { action: "extended", platform: "" },
  scriptId: null,
  scriptName: "",
  scriptSha256: "",
  scriptChanged: false,
  scriptCurrentSha256: "",
  scriptMissing: false,
  scriptArgs: [],
  targets: { deviceIds: [] },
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
  nextRunAt: "2026-12-01T02:00:00Z",
  lastRunAt: null,
  createdAt: "2026-11-01T10:00:00Z",
  updatedAt: "2026-11-01T10:00:00Z",
  canEdit: true,
  ...extra,
});

function routes(tasks: ScheduledTask[], extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(ADMIN),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /organizations/:id/maintenance-windows": ok({ windows: [] }),
    "GET /scheduled-tasks": ok({ items: tasks }),
    "GET /scripts": ok({ items: [] }),
    "GET /script-categories": ok({ items: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("a scheduled drive self-test", () => {
  it("is set in the task form: which test and where, saved as a step with no script", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes([], { "POST /scheduled-tasks": (r: FakeRequest) => ({ status: 201, body: task(r.body as Partial<ScheduledTask>) }) }),
    );
    renderApp("/scheduled");
    await user.click(await screen.findByRole("button", { name: "New scheduled task" }));
    const dialog = await screen.findByRole("dialog", { name: "New scheduled task" });
    await user.type(within(dialog).getByLabelText(/^Name/), "Monthly drive test");
    await user.selectOptions(within(dialog).getByLabelText(/^Organization/), "Northwind Traders");
    await user.selectOptions(within(dialog).getByLabelText(/^Action/), "Test the drives (SMART self-test)");
    // The script picker is gone; the test and where it runs are asked instead.
    expect(within(dialog).queryByLabelText(/^Script/)).not.toBeInTheDocument();
    expect(within(dialog).getByText(/a failed test makes the disk Failing/)).toBeInTheDocument();
    expect(within(dialog).getByText(/Linux computers need smartctl installed/)).toBeInTheDocument();
    await user.selectOptions(within(dialog).getByLabelText("Test"), "Extended (minutes to hours)");
    await user.selectOptions(within(dialog).getByLabelText("On"), "Linux only");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("POST /scheduled-tasks")).toHaveLength(1));
    const body = server.call("POST /scheduled-tasks").body as Record<string, unknown>;
    expect(body).toMatchObject({ name: "Monthly drive test", organizationId: "o1", stepKind: "selftest", step: { action: "extended", platform: "linux" } });
    expect(body.scriptId).toBeUndefined();
  });

  it("is listed in words, and edited with its test and place filled in", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes([task({ step: { action: "short", platform: "windows" } })], {
        "PATCH /scheduled-tasks/:id": (r: FakeRequest) => ok(task(r.body as Partial<ScheduledTask>)),
      }),
    );
    renderApp("/scheduled");
    const row = (await screen.findByText("Monthly drive test")).closest("tr") as HTMLElement;
    expect(within(row).getByText(/Short drive self-test \(Windows only\)/)).toBeInTheDocument();
    await user.click(within(row).getByRole("button", { name: "Edit Monthly drive test" }));
    const dialog = await screen.findByRole("dialog", { name: "Edit Monthly drive test" });
    expect(within(dialog).getByLabelText("Test")).toHaveValue("short");
    expect(within(dialog).getByLabelText("On")).toHaveValue("windows");
    // The kind of task cannot change.
    expect(within(dialog).getByLabelText(/^Action/)).toBeDisabled();
    await user.selectOptions(within(dialog).getByLabelText("Test"), "extended");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PATCH /scheduled-tasks/:id")).toHaveLength(1));
    expect(server.call("PATCH /scheduled-tasks/:id").body).toMatchObject({ step: { action: "extended", platform: "windows" } });
  });
});
