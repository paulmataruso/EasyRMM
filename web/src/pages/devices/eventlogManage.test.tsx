import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { EventlogEvent, EventlogRequest, EventlogResult, EventlogRun, Permission } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { MODE_TEXT, modeOf, warningsFor } from "./eventlog/ManageChannel";

// Managing a log (ADR-0068, slices 4 and 6): settings, undo and clearing, on the Event logs tab.

const AGENT = { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-26T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const PC = device("d1", "PC-12", { platform: "windows", agent: AGENT, online: true });

const BASE: Permission[] = ["org.view", "site.view", "device.view", "log.view", "eventlog.view", "job.view", "job.view_sensitive", "job.manage"];
const TECH = sessionView({ isSuperAdmin: false, permissions: BASE });
const MANAGER = sessionView({ isSuperAdmin: false, permissions: [...BASE, "eventlog.manage"] as Permission[] });
const ORG_ADMIN = sessionView({ isSuperAdmin: false, permissions: [...BASE, "eventlog.manage", "eventlog.clear_security", "log.view_sensitive"] as Permission[] });

const CHANNELS: EventlogResult = {
  state: "reported",
  complete: true,
  kind: "eventlog_query",
  runStatus: "succeeded",
  op: "channels",
  sensitive: false,
  crash: { value: 1, set: true },
  channels: [
    { name: "Application", type: "admin", enabled: true, count: 1200, size: 1048576, maxSize: 20 << 20, retention: false, autoBackup: false },
    { name: "Security", type: "admin", enabled: true, count: 90000, maxSize: 128 << 20 },
    { name: "System", type: "admin", enabled: true, count: 3400, maxSize: 20 << 20 },
  ],
  end: { complete: true, returned: 3, read: 0, stoppedBy: "end" },
};
const PAGE: EventlogResult = {
  state: "reported",
  complete: true,
  kind: "eventlog_query",
  runStatus: "succeeded",
  op: "query",
  sensitive: false,
  clock: new Date().toISOString(),
  pos: [{ channel: "System", state: "ok" }],
  events: [] as EventlogEvent[],
  end: { complete: true, returned: 0, read: 0, stoppedBy: "end" },
};
const CHANGED: EventlogResult = {
  state: "reported",
  complete: true,
  kind: "eventlog_manage",
  runStatus: "succeeded",
  op: "configure",
  sensitive: false,
  change: {
    channel: "Application",
    applied: true,
    before: { enabled: true, maxSize: 20 << 20, mode: "overwrite" },
    after: { enabled: true, maxSize: 64 << 20, mode: "archive" },
  },
};
const CLEARED: EventlogResult = {
  state: "reported",
  complete: true,
  kind: "eventlog_manage",
  runStatus: "succeeded",
  op: "clear",
  sensitive: false,
  cleared: { channel: "Application", countBefore: 1200, sizeBefore: 1048576, backup: "EasyRMM-cleared-Application-20261203T100000Z.evtx", backupSize: 4096, backupSha256: "ab".repeat(32), cleared: true, countAfter: 0 },
};

type Reply = ReturnType<typeof ok>;

function routes(session: ReturnType<typeof sessionView>, manage?: (op: string) => Reply) {
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(PC),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /eventlog/presets": ok({ items: [] }),
    "GET /eventlog/saved-searches": ok({ items: [] }),
    "POST /devices/:id/eventlog": (req: { body: unknown }): Reply => {
      const q = req.body as EventlogRequest;
      const run: EventlogRun = { jobId: "j1", runId: `r-${q.op}`, op: q.op, sensitive: false, expiresAt: "2026-12-03T10:00:00Z" };
      return ok(run);
    },
    "POST /devices/:id/eventlog/manage": (req: { body: unknown }): Reply => {
      const op = (req.body as { op: string }).op;
      return manage?.(op) ?? ok({ jobId: "j9", runId: op === "clear" ? "r-clear" : "r-change", op, sensitive: false, expiresAt: "2026-12-03T10:00:00Z" });
    },
    "POST /job-runs/:id/cancel": ok({}),
    "GET /job-runs": ok({ items: [] }),
    "GET /job-runs/:id/eventlog": (req: { params: Record<string, string> }): Reply => {
      const id = req.params.id ?? "";
      return ok(id === "r-change" ? CHANGED : id === "r-clear" ? CLEARED : id === "r-channels" ? CHANNELS : PAGE);
    },
  } as Parameters<typeof installFakeApi>[0];
}

type User = ReturnType<typeof userEvent.setup>;

/** Leaves exactly one log chosen: the tab starts with System and Application. */
async function pickOne(user: User, name: string) {
  await screen.findByRole("checkbox", { name: "System" });
  await user.click(screen.getByRole("radio", { name: "All events" }));
  for (const other of ["System", "Application", "Security"]) {
    const box = screen.getByRole("checkbox", { name: other }) as HTMLInputElement;
    if (other !== name && box.checked) await user.click(box);
  }
  const box = screen.getByRole("checkbox", { name }) as HTMLInputElement;
  if (!box.checked) await user.click(box);
}

describe("managing a log", () => {
  it("is offered only to someone who may change logs", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(TECH));
    renderApp("/devices/d1?tab=eventlog");
    await pickOne(user, "Application");
    expect(screen.queryByText("Manage Application")).not.toBeInTheDocument();
  });

  it("changes the size and retention with the warning read, and offers undo from what the computer reported", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(MANAGER));
    renderApp("/devices/d1?tab=eventlog");
    await pickOne(user, "Application");
    await screen.findByText("Manage Application");
    const size = screen.getByLabelText("Maximum size (MiB)");
    await user.clear(size);
    await user.type(size, "64");
    await user.selectOptions(screen.getByLabelText("When the log is full"), "archive");
    expect(screen.getByText(/Archiving keeps every full log/)).toBeInTheDocument();
    const apply = screen.getByRole("button", { name: "Apply" });
    expect(apply).toBeDisabled();
    await user.click(screen.getByRole("checkbox", { name: /I have read what this change does/ }));
    await user.click(apply);
    await screen.findByText("Changed on the computer");
    expect(server.callsTo("POST /devices/:id/eventlog/manage")[0]!.body).toEqual({
      op: "configure",
      channel: "Application",
      setting: { maxSize: 64 << 20, mode: "archive" },
      agreed: true,
      typedDevice: "",
      typedChannel: "",
    });
    expect(screen.getByText(/20\.0 MiB, overwrite events as needed, on/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Undo this change" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/eventlog/manage")[1]!.body).toMatchObject({ op: "undo", channel: "Application", previousRunId: "r-change" }));
  });

  it("clears a log only with both names typed, and shows the backup it saved", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(MANAGER));
    renderApp("/devices/d1?tab=eventlog");
    await pickOne(user, "Application");
    await user.click(await screen.findByRole("button", { name: "Clear this log…" }));
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Clear the log" });
    expect(go).toBeDisabled();
    await user.type(within(dialog).getByLabelText("Type the computer's name"), "pc-12");
    await user.type(within(dialog).getByLabelText("Type the log's name"), "Application");
    await user.click(within(dialog).getByRole("checkbox"));
    await user.click(go);
    await screen.findByText("Log cleared");
    expect(server.callsTo("POST /devices/:id/eventlog/manage")[0]!.body).toMatchObject({ op: "clear", channel: "Application", typedDevice: "pc-12", typedChannel: "Application", agreed: true });
    expect(screen.getByText(/EasyRMM-cleared-Application-20261203T100000Z\.evtx/)).toBeInTheDocument();
    expect(screen.getByText("ab".repeat(32))).toBeInTheDocument();
  });

  it("shows the server's refusal", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(MANAGER, () => fail(409, "change_open", "Another change to the event logs of PC-12 is still under way.") as Reply));
    renderApp("/devices/d1?tab=eventlog");
    await pickOne(user, "System");
    await screen.findByText("Manage System");
    expect(screen.getByRole("checkbox", { name: /Log is on/ })).toBeDisabled();
    await user.selectOptions(screen.getByLabelText("When the log is full"), "archive");
    await user.click(screen.getByRole("checkbox", { name: /I have read what this change does/ }));
    await user.click(screen.getByRole("button", { name: "Apply" }));
    expect(await screen.findByText(/still under way/)).toBeInTheDocument();
  });

  it("refuses do-not-overwrite while the computer stops on audit failure", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(MANAGER));
    renderApp("/devices/d1?tab=eventlog");
    await pickOne(user, "Application");
    await screen.findByText("Manage Application");
    await user.selectOptions(screen.getByLabelText("When the log is full"), "keep");
    expect(screen.getByText(/no log is set not to overwrite through EasyRMM/)).toBeInTheDocument();
    await user.click(screen.getByRole("checkbox", { name: /I have read what this change does/ }));
    expect(screen.getByRole("button", { name: "Apply" })).toBeDisabled();
  });

  it("offers the Security log only with its own permission, only overwrite as needed, and asks for the names when the size changes", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(ORG_ADMIN));
    renderApp("/devices/d1?tab=eventlog");
    await pickOne(user, "Security");
    await screen.findByText("Manage Security");
    const mode = screen.getByLabelText("When the log is full");
    expect(mode).toHaveDisplayValue("Overwrite events as needed");
    expect(mode.querySelectorAll("option")).toHaveLength(1);
    expect(screen.getByText(/This computer stops if its Security log fills/)).toBeInTheDocument();
    const size = screen.getByLabelText("Maximum size (MiB)");
    await user.clear(size);
    await user.type(size, "64");
    expect(screen.getByText(/Making the Security log smaller loses its oldest events/)).toBeInTheDocument();
    expect(screen.getByLabelText("Type the computer's name")).toBeInTheDocument();
    expect(screen.getByLabelText("Type the log's name")).toBeInTheDocument();
  });

  it("does not offer the Security log to a site-level manager", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(MANAGER));
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    // The Security log is locked for them in the tree altogether.
    expect(screen.getByRole("checkbox", { name: "Security" })).toBeDisabled();
    await user.click(screen.getByRole("radio", { name: "All events" }));
    expect(screen.queryByText("Manage Security")).not.toBeInTheDocument();
  });

  it("reads a channel's mode and warns about what a change does", () => {
    const c = { name: "Application", type: "admin" as const, enabled: true, maxSize: 20 << 20, retention: true, autoBackup: true };
    expect(modeOf(c)).toBe("archive");
    expect(modeOf({ ...c, autoBackup: false })).toBe("keep");
    expect(modeOf({ ...c, retention: false })).toBe("overwrite");
    expect(Object.keys(MODE_TEXT)).toEqual(["overwrite", "archive", "keep"]);
    expect(warningsFor(c, { mode: "keep", enabled: true, sizeMiB: 20 })).toEqual([expect.stringMatching(/records nothing more/)]);
    expect(warningsFor({ ...c, name: "X/Analytic", type: "analytic", enabled: false }, { mode: "archive", enabled: true, sizeMiB: 20 })).toHaveLength(1);
    expect(warningsFor({ ...c, enabled: true }, { mode: "archive", enabled: false, sizeMiB: 20 })[0]).toMatch(/records nothing/);
  });
});
