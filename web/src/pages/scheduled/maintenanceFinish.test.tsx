import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { ScheduleCalendar as Calendar, ScheduledTask, ScheduledTaskRun } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { entryNote, entryTone, monthGrid } from "./ScheduleCalendar";

// Feature 11, slices 4 and 5: approval of a sensitive task, the dry run, the execution report with a retry of only what
// failed, and the calendar.

const ADMIN = sessionView({ isSuperAdmin: true });

const task = (extra: Partial<ScheduledTask> = {}): ScheduledTask => ({
  id: "t1",
  organizationId: "o1",
  organizationName: "Northwind Traders",
  siteId: null,
  siteName: "",
  name: "Nightly restart",
  schedule: { kind: "daily", at: "03:00" },
  stepKind: "restart",
  step: {},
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
  needsApproval: true,
  approved: false,
  approvedAt: null,
  approvedByEmail: "",
  state: "active",
  nextRunAt: "2026-12-14T03:00:00Z",
  lastRunAt: null,
  createdAt: "2026-12-01T10:00:00Z",
  updatedAt: "2026-12-01T10:00:00Z",
  canEdit: true,
  ...extra,
});

const run = (extra: Partial<ScheduledTaskRun> = {}): ScheduledTaskRun => ({
  id: "r1",
  taskId: "t1",
  occurrenceKey: "2026-12-13T03:00:00Z",
  scheduledFor: "2026-12-13T03:00:00Z",
  state: "succeeded",
  detail: " Made 1 job(s).",
  startedAt: "2026-12-13T03:00:01Z",
  completedAt: "2026-12-13T03:00:02Z",
  jobIds: ["j1"],
  outcome: "partial",
  assessedAt: "2026-12-13T03:10:00Z",
  retryOf: null,
  failed: 1,
  retried: false,
  ...extra,
});

const report = {
  total: 2,
  succeeded: 1,
  failed: 1,
  canceled: 0,
  statuses: { failed: 1, succeeded: 1 },
  truncated: false,
  devices: [
    { deviceId: "d2", name: "SRV-FILE", status: "failed", exitCode: 1, error: "Access denied", jobId: "j1" },
    { deviceId: "d1", name: "SRV-APP", status: "succeeded", exitCode: 0, jobId: "j1" },
  ],
};

function routes(tasks: ScheduledTask[], extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(ADMIN),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /scheduled-tasks": ok({ items: tasks }),
    "GET /scheduled-tasks/:id": ok(tasks[0]),
    "GET /scripts": ok({ items: [] }),
    "GET /script-categories": ok({ items: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("the calendar's words", () => {
  it("builds whole weeks, Monday first", () => {
    const weeks = monthGrid(2026, 11); // December 2026 begins on a Tuesday
    expect(weeks.every((w) => w.length === 7)).toBe(true);
    expect(weeks[0]![0]!.getDay()).toBe(1);
    expect(weeks[0]![1]!.getDate()).toBe(1);
    expect(weeks.flat().some((d) => d.getMonth() === 11 && d.getDate() === 31)).toBe(true);
  });

  it("tones a run by what it came to, and a coming run by whether it will start", () => {
    const base = { kind: "run" as const, state: "succeeded", outcome: "", outsideWindow: false, waiting: false };
    expect(entryTone(base)).toBe("ok");
    expect(entryTone({ ...base, outcome: "partial" })).toBe("warn");
    expect(entryTone({ ...base, outcome: "failed", state: "failed" })).toBe("danger");
    expect(entryTone({ ...base, state: "skipped" })).toBe("neutral");
    expect(entryTone({ ...base, kind: "upcoming" })).toBe("info");
    expect(entryTone({ ...base, kind: "upcoming", outsideWindow: true })).toBe("warn");
  });

  it("says why a coming run will be skipped", () => {
    const e = { kind: "upcoming" as const, outsideWindow: false, waiting: false, windowName: "Night" };
    expect(entryNote(e)).toBe("");
    expect(entryNote({ ...e, outsideWindow: true })).toContain('"Night"');
    expect(entryNote({ ...e, waiting: true })).toContain("approval");
    expect(entryNote({ ...e, kind: "run" as never, waiting: true })).toBe("");
  });
});

describe("a sensitive task", () => {
  it("shows that it waits, and is approved after the dry run lists its computers", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes([task()], {
        "GET /scheduled-tasks/:id/preview": ok({ devices: [{ id: "d1", name: "SRV-APP", platform: "windows", online: true }], count: 1, offline: 0, held: "" }),
        "POST /scheduled-tasks/:id/approve": ok(task({ approved: true })),
      }),
    );
    renderApp("/scheduled");
    const row = (await screen.findByText("Nightly restart")).closest("tr") as HTMLElement;
    expect(within(row).getByText("Waiting for approval")).toBeInTheDocument();
    await user.click(within(row).getByRole("button", { name: "Approve Nightly restart" }));
    const dialog = await screen.findByRole("dialog", { name: "Approve Nightly restart" });
    expect(await within(dialog).findByText("SRV-APP")).toBeInTheDocument();
    expect(within(dialog).getByText(/Nothing runs now/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Approve" }));
    await waitFor(() => expect(server.callsTo("POST /scheduled-tasks/:id/approve")).toHaveLength(1));
  });

  it("has a dry run that only looks", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes([task({ approved: true })], {
        "GET /scheduled-tasks/:id/preview": ok({ devices: [], count: 0, offline: 2, held: "the maintenance window is not open." }),
      }),
    );
    renderApp("/scheduled");
    const row = (await screen.findByText("Nightly restart")).closest("tr") as HTMLElement;
    expect(within(row).queryByText("Waiting for approval")).not.toBeInTheDocument();
    expect(within(row).queryByRole("button", { name: /^Approve/ })).not.toBeInTheDocument();
    await user.click(within(row).getByRole("button", { name: "Dry run of Nightly restart" }));
    const dialog = await screen.findByRole("dialog", { name: "Dry run of Nightly restart" });
    expect(await within(dialog).findByText(/It would not start now: the maintenance window is not open/)).toBeInTheDocument();
    expect(within(dialog).queryByRole("button", { name: "Approve" })).not.toBeInTheDocument();
    expect(server.callsTo("POST /scheduled-tasks/:id/approve")).toHaveLength(0);
  });
});

describe("the execution report", () => {
  it("lists each computer, and retries only the ones that failed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes([task({ approved: true })], {
        "GET /scheduled-tasks/:id/runs": ok({ items: [run()] }),
        "GET /scheduled-tasks/:id/runs/:run": ok(run({ report })),
        "POST /scheduled-tasks/:id/runs/:run/retry": { status: 201, body: run({ id: "r2", retryOf: "r1", outcome: "", failed: 0 }) },
      }),
    );
    renderApp("/scheduled");
    await user.click(await screen.findByRole("button", { name: "History of Nightly restart" }));
    const history = await screen.findByRole("dialog", { name: "History of Nightly restart" });
    expect(within(history).getByText("1 failed")).toBeInTheDocument();
    await user.click(within(history).getByRole("button", { name: /^Report of the run scheduled for/ }));
    const dialog = await screen.findByRole("dialog", { name: "Report: Nightly restart" });
    expect(await within(dialog).findByText("SRV-FILE")).toBeInTheDocument();
    expect(within(dialog).getByText("Access denied")).toBeInTheDocument();
    expect(within(dialog).getByText(/1 finished, 1 failed/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: /Retry the 1 computer that failed/ }));
    await waitFor(() => expect(server.callsTo("POST /scheduled-tasks/:id/runs/:run/retry")).toHaveLength(1));
    expect(server.call("POST /scheduled-tasks/:id/runs/:run/retry").params.run).toBe("r1");
  });

  it("asks before retrying with a script that changed, and names the version it acknowledges", async () => {
    const user = userEvent.setup();
    const current = "b".repeat(64);
    const server = installFakeApi(
      routes([task({ approved: true, state: "completed", scriptName: "Nightly", scriptSha256: "a".repeat(64), scriptChanged: true, scriptCurrentSha256: current })], {
        "GET /scheduled-tasks/:id/runs": ok({ items: [run()] }),
        "GET /scheduled-tasks/:id/runs/:run": ok(run({ report })),
        "POST /scheduled-tasks/:id/runs/:run/retry": { status: 201, body: run({ id: "r2", retryOf: "r1", outcome: "", failed: 0 }) },
      }),
    );
    renderApp("/scheduled");
    await user.click(await screen.findByRole("button", { name: "History of Nightly restart" }));
    await user.click(await screen.findByRole("button", { name: /^Report of the run scheduled for/ }));
    const dialog = await screen.findByRole("dialog", { name: "Report: Nightly restart" });
    await within(dialog).findByText("SRV-FILE");
    await user.click(within(dialog).getByRole("button", { name: /Retry the 1 computer that failed/ }));
    // Nothing is sent until it is confirmed.
    expect(server.callsTo("POST /scheduled-tasks/:id/runs/:run/retry")).toHaveLength(0);
    const confirm = await screen.findByRole("dialog", { name: "The script has changed" });
    expect(within(confirm).getByText("bbbbbbbbbbbb")).toBeInTheDocument();
    await user.click(within(confirm).getByRole("button", { name: "Retry with the current script" }));
    await waitFor(() => expect(server.callsTo("POST /scheduled-tasks/:id/runs/:run/retry")).toHaveLength(1));
    expect(server.call("POST /scheduled-tasks/:id/runs/:run/retry").body).toEqual({ acknowledgeScript: current });
  });

  it("offers no retry once it was made, or to someone who cannot change the task", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes([task({ approved: true, canEdit: false })], {
        "GET /scheduled-tasks/:id/runs": ok({ items: [run({ retried: true })] }),
        "GET /scheduled-tasks/:id/runs/:run": ok(run({ report, retried: true })),
      }),
    );
    renderApp("/scheduled");
    await user.click(await screen.findByRole("button", { name: "History of Nightly restart" }));
    await user.click(await screen.findByRole("button", { name: /^Report of the run scheduled for/ }));
    const dialog = await screen.findByRole("dialog", { name: "Report: Nightly restart" });
    await within(dialog).findByText("SRV-FILE");
    expect(within(dialog).queryByRole("button", { name: /^Retry/ })).not.toBeInTheDocument();
  });
});

describe("deleting a finished task", () => {
  it("offers Delete on a completed task only, and confirms it", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes([task({ id: "t1", name: "One-off", state: "completed" }), task({ id: "t2", name: "Nightly", state: "active" })], {
        "DELETE /scheduled-tasks/:id": { status: 204, body: null },
      }),
    );
    renderApp("/scheduled");
    await screen.findByText("Nightly");
    expect(screen.queryByRole("button", { name: "Delete Nightly" })).not.toBeInTheDocument();
    await user.click(await screen.findByRole("button", { name: "Delete One-off" }));
    expect(server.callsTo("DELETE /scheduled-tasks/:id")).toHaveLength(0);
    const confirm = await screen.findByRole("dialog", { name: "Delete this task?" });
    await user.click(within(confirm).getByRole("button", { name: "Delete task" }));
    await waitFor(() => expect(server.callsTo("DELETE /scheduled-tasks/:id")).toHaveLength(1));
    expect(server.call("DELETE /scheduled-tasks/:id").params.id).toBe("t1");
  });
});

describe("the calendar", () => {
  it("shows runs and maintenance windows by day, with the runs that will be skipped marked", async () => {
    const user = userEvent.setup();
    const now = new Date();
    const at = (h: number) => new Date(now.getFullYear(), now.getMonth(), 15, h, 0, 0).toISOString();
    const cal: Calendar = {
      entries: [
        {
          kind: "run",
          taskId: "t1",
          taskName: "Nightly restart",
          stepKind: "restart",
          organizationId: "o1",
          organizationName: "Northwind Traders",
          siteId: null,
          siteName: "",
          at: at(3),
          state: "succeeded",
          outcome: "partial",
          runId: "r1",
          windowName: "",
          outsideWindow: false,
          waiting: false,
        },
        {
          kind: "upcoming",
          taskId: "t2",
          taskName: "Patch reboot",
          stepKind: "restart",
          organizationId: "o1",
          organizationName: "Northwind Traders",
          siteId: null,
          siteName: "",
          at: at(23),
          state: "active",
          outcome: "",
          runId: null,
          windowName: "Night",
          outsideWindow: true,
          waiting: false,
        },
      ],
      windows: [{ windowId: "w1", siteId: "s1", siteName: "Head office", name: "Night", purpose: "tasks", enabled: true, start: at(1), end: at(5) }],
    };
    const server = installFakeApi(
      routes([task()], {
        "GET /scheduled-tasks/calendar": ok(cal),
        "GET /scheduled-tasks/:id/runs/:run": ok(run({ report })),
      }),
    );
    renderApp("/scheduled?view=calendar");
    const grid = await screen.findByRole("grid");
    expect(await within(grid).findByText(/Nightly restart/)).toBeInTheDocument();
    expect(within(grid).getByText(/Patch reboot/).closest("button")).toHaveAttribute("title", expect.stringContaining('Outside the maintenance window "Night"'));
    expect(within(grid).getByText(/Head office: Night/)).toBeInTheDocument();
    const query = server.call("GET /scheduled-tasks/calendar").query;
    expect(query.get("from")).toBeTruthy();
    expect(query.get("to")).toBeTruthy();
    // A run opens its report; a coming one does not.
    await user.click(within(grid).getByText(/Nightly restart/));
    expect(await screen.findByRole("dialog", { name: "Report: Nightly restart" })).toBeInTheDocument();
  });
});
