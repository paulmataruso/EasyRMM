import { beforeEach, describe, expect, it, vi } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { CollectedLogEvent, CollectedLogPage, CollectedLogTimeline, EventlogPreset, EventlogRequest, EventlogResult, EventlogRun, EventlogSavedSearch } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { idsToText, providerList } from "./eventlog/eventlogText";
import { collectedChannel } from "./collectedLogsText";

const AGENT = { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-03T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const PC = device("d1", "PC-12", { platform: "windows", agent: AGENT, online: true });
const TUX = device("d2", "TUX", { platform: "linux", agent: AGENT, online: true });

const TECH = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "log.view", "eventlog.view", "job.view", "job.view_sensitive", "job.manage"] });
const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "log.view", "eventlog.view", "log.view_sensitive", "job.view", "job.view_sensitive", "job.manage"] });
const LOGS_ONLY = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "log.view"] });

const PRESETS: EventlogPreset[] = [
  { key: "unexpected-shutdowns", name: "Unexpected shutdowns", description: "Kernel-Power 41 and 6008.", channels: ["System"], providers: ["Microsoft-Windows-Kernel-Power", "EventLog"], ids: [{ from: 41 }, { from: 6008 }], time: { last: "7d" } },
  { key: "auth-failures", name: "Authentication failures", description: "Failed sign-ins.", channels: ["Security"], ids: [{ from: 4625 }], time: { last: "7d" }, sensitive: true },
];

const CHANNELS: EventlogResult = {
  state: "reported",
  complete: true,
  kind: "eventlog_query",
  runStatus: "succeeded",
  op: "channels",
  sensitive: false,
  channels: [
    { name: "Application", type: "admin", enabled: true },
    { name: "Security", type: "admin", enabled: true },
    { name: "System", type: "admin", enabled: true },
  ],
  end: { complete: true, returned: 3, read: 0, stoppedBy: "end" },
};

const EVENT = {
  log: "System", channel: "System", record: 7, provider: "Service Control Manager", id: 7034, version: 0, level: 2, task: 0, opcode: 0, keywords: "0x8080000000000000",
  time: "2026-12-03T10:00:00Z", computer: "PC-12", message: "A service stopped.", xml: "<Event/>",
};

const PAGE: EventlogResult = {
  state: "reported", complete: true, kind: "eventlog_query", runStatus: "succeeded", op: "query", sensitive: false, readAt: "2026-12-03T10:00:05Z",
  pos: [{ channel: "System", state: "ok" }], events: [EVENT], end: { complete: true, returned: 1, read: 1, stoppedBy: "end", cursor: { channels: [{ channel: "System", record: 7, done: true }] } },
};

const SUMMARY: EventlogResult = {
  state: "reported", complete: true, kind: "eventlog_query", runStatus: "succeeded", op: "summary", sensitive: false,
  summary: {
    bucket: "hour", total: 1234,
    groups: [{ provider: "Service Control Manager", id: 7034, level: 2, count: 900 }, { provider: "disk", id: 7, level: 2, count: 334 }],
    buckets: [{ start: "2026-12-03T09:00:00Z", count: 600 }, { start: "2026-12-03T10:00:00Z", count: 634 }],
  },
  end: { complete: true, returned: 2, read: 1234, stoppedBy: "end" },
};

const ARCHIVES: EventlogResult = {
  state: "reported", complete: true, kind: "eventlog_query", runStatus: "succeeded", op: "archives", sensitive: false,
  archives: [{ name: "Archive-System-2026-11-01-10-00-00-000", channel: "System", size: 5 << 20, modified: "2026-11-01T10:00:00Z" }],
  end: { complete: true, returned: 1, read: 0, stoppedBy: "end" },
};

type Reply = ReturnType<typeof ok>;

function routes(session: ReturnType<typeof sessionView>, extra: Record<string, unknown> = {}, dev = PC) {
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(dev),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /eventlog/presets": ok({ items: PRESETS }),
    "GET /eventlog/saved-searches": ok({ items: [] }),
    "GET /devices/:id/collected-logs/trends": ok({ days: [] }),
    "GET /logs/scheduled-purges": ok({ items: [] }),
    "GET /devices/:id/collected-logs/status": ok({}),
    "POST /devices/:id/eventlog": (req: { body: unknown }): Reply => {
      const q = req.body as EventlogRequest;
      const run: EventlogRun = { jobId: "j1", runId: `r-${q.op}`, op: q.op, sensitive: q.sensitive === true, expiresAt: "2026-12-03T10:05:00Z" };
      return ok(run);
    },
    "POST /job-runs/:id/cancel": ok({}),
    "GET /job-runs": ok({ items: [] }),
    "GET /job-runs/:id/eventlog": (req: { params: Record<string, string> }): Reply => {
      const id = req.params.id ?? "";
      return ok(id === "r-channels" ? CHANNELS : id === "r-summary" ? SUMMARY : id === "r-archives" ? ARCHIVES : PAGE);
    },
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

type User = ReturnType<typeof userEvent.setup>;
const openAll = (user: User) => user.click(screen.getByRole("radio", { name: "All events" }));
const ops = (server: ReturnType<typeof installFakeApi>) => server.callsTo("POST /devices/:id/eventlog").map((c) => c.body as EventlogRequest);

beforeEach(() => {
  Object.defineProperty(URL, "createObjectURL", { configurable: true, writable: true, value: vi.fn(() => "blob:test") });
  Object.defineProperty(URL, "revokeObjectURL", { configurable: true, writable: true, value: vi.fn() });
});

describe("presets and saved searches", () => {
  it("fills the filters from a preset and runs it, leaving the Security preset to those who may see that log", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(TECH));
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    const select = await screen.findByLabelText("Preset or saved search");
    expect(within(select).getByRole("option", { name: /Authentication failures \(needs permission/ })).toBeDisabled();
    await user.selectOptions(select, "p:unexpected-shutdowns");
    expect(screen.getByText("Kernel-Power 41 and 6008.")).toBeInTheDocument();
    await waitFor(() =>
      expect(ops(server).find((q) => q.op === "query" && q.providers?.length === 2)).toEqual({
        op: "query",
        channels: ["System"],
        ids: [{ from: 41 }, { from: 6008 }],
        providers: ["Microsoft-Windows-Kernel-Power", "EventLog"],
        time: { last: "7d" },
      }),
    );
    expect((screen.getByLabelText("Event IDs") as HTMLInputElement).value).toBe("41, 6008");
    expect((screen.getByLabelText("Provider") as HTMLInputElement).value).toBe("Microsoft-Windows-Kernel-Power; EventLog");
  });

  it("offers the Security preset to one who may see the Security log, and asks for it as sensitive", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(ADMIN));
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    await user.selectOptions(await screen.findByLabelText("Preset or saved search"), "p:auth-failures");
    await waitFor(() => expect(ops(server).some((q) => q.op === "query" && q.channels?.[0] === "Security" && q.sensitive === true && q.ids?.[0]?.from === 4625)).toBe(true));
  });

  it("saves the filters without the text, and applies a saved search with its text left to type again", async () => {
    const user = userEvent.setup();
    let saved: EventlogSavedSearch[] = [];
    const server = installFakeApi(
      routes(TECH, {
        "GET /eventlog/saved-searches": () => ok({ items: saved }),
        "POST /eventlog/saved-searches": (req: { body: unknown }) => {
          const b = req.body as { name: string; filter: EventlogSavedSearch["filter"]; hasText: boolean };
          saved = [{ id: "s1", name: b.name, filter: b.filter, hasText: b.hasText, createdAt: "2026-12-03T10:00:00Z" }];
          return { status: 201, body: saved[0] };
        },
        "DELETE /eventlog/saved-searches/:id": () => {
          saved = [];
          return { status: 204 };
        },
      }),
    );
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    await user.type(screen.getByLabelText("Event IDs"), "7034");
    await user.type(screen.getByLabelText("Text"), "secret-marker");
    await user.click(screen.getByRole("button", { name: "Save this search" }));
    expect(screen.getByText(/the text of a search is not/)).toBeInTheDocument();
    await user.type(screen.getByLabelText("Name of the saved search"), "Service stops");
    await user.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("POST /eventlog/saved-searches")).toHaveLength(1));
    const body = server.call("POST /eventlog/saved-searches").body as { name: string; hasText: boolean; filter: Record<string, unknown> };
    expect(body.name).toBe("Service stops");
    expect(body.hasText).toBe(true);
    expect(JSON.stringify(body)).not.toContain("secret-marker");
    expect(body.filter.ids).toEqual([{ from: 7034 }]);
    // Choose it: the text is cleared and a note says it must be typed again.
    await user.selectOptions(await screen.findByLabelText("Preset or saved search"), "s:s1");
    expect(await screen.findByText(/This search had text/)).toBeInTheDocument();
    expect((screen.getByLabelText("Text") as HTMLInputElement).value).toBe("");
    await user.click(screen.getByRole("button", { name: "Delete the saved search Service stops" }));
    await waitFor(() => expect(server.callsTo("DELETE /eventlog/saved-searches/:id")).toHaveLength(1));
  });

  it("shows the server's refusal to save", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(TECH, { "POST /eventlog/saved-searches": () => fail(409, "name_taken", "You already have a saved search with that name.") }));
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    await user.click(screen.getByRole("button", { name: "Save this search" }));
    await user.type(screen.getByLabelText("Name of the saved search"), "dup");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(await screen.findByText("You already have a saved search with that name.")).toBeInTheDocument();
  });
});

describe("counts and archives", () => {
  it("counts the filters without their text, shows the groups and links a group to its events", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(TECH));
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    await user.type(screen.getByLabelText("Text"), "hello");
    await user.click(screen.getByRole("button", { name: "Count these events" }));
    const table = await screen.findByRole("table", { name: "Counts by provider and event ID" });
    const sent = ops(server).find((q) => q.op === "summary");
    expect(sent).toMatchObject({ op: "summary", channels: ["System", "Application"], time: { last: "24h" } });
    expect(sent?.text).toBeUndefined();
    expect(screen.getByText("1,234")).toBeInTheDocument();
    expect(screen.getByRole("img", { name: "Events by the hour" })).toBeInTheDocument();
    expect(within(table).getByText("900")).toBeInTheDocument();
    await user.click(within(table).getByRole("button", { name: "Show the events of disk 7" }));
    await waitFor(() => expect(ops(server).some((q) => q.op === "query" && q.providers?.[0] === "disk" && q.ids?.[0]?.from === 7)).toBe(true));
  });

  it("shows the trend of one ID by the day over thirty days, from what the computer's log holds", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(TECH));
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    await user.click(screen.getByRole("button", { name: "Count these events" }));
    const table = await screen.findByRole("table", { name: "Counts by provider and event ID" });
    await user.click(within(table).getByRole("button", { name: "Show the trend of disk 7" }));
    expect(await screen.findByLabelText("Trend of disk 7")).toBeInTheDocument();
    const sent = ops(server).filter((q) => q.op === "summary").at(-1);
    expect(sent).toMatchObject({ providers: ["disk"], ids: [{ from: 7 }], time: { last: "30d" } });
  });

  it("counts a range of any time as thirty days, since a count needs a range", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(TECH));
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    await user.selectOptions(screen.getByLabelText("Time range"), "any");
    await user.click(screen.getByRole("button", { name: "Count these events" }));
    await screen.findByRole("table", { name: "Counts by provider and event ID" });
    expect(ops(server).find((q) => q.op === "summary")?.time).toEqual({ last: "30d" });
  });

  it("lists the archived logs and searches one by its name", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(TECH));
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    await user.click(screen.getByRole("button", { name: "Show archived logs" }));
    const box = await screen.findByRole("checkbox", { name: "Archive-System-2026-11-01-10-00-00-000" });
    await user.click(box);
    await waitFor(() => expect(ops(server).some((q) => q.op === "query" && q.channels?.includes("Archive-System-2026-11-01-10-00-00-000"))).toBe(true));
  });
});

describe("export", () => {
  it("exports the events shown as CSV from the run's result, and one selected event", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(TECH, { "GET /job-runs/:id/eventlog/export": () => ({ status: 200, body: "Time,Computer\n" }) }),
    );
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    const table = await screen.findByRole("table", { name: "Events" });
    await user.click(screen.getByRole("button", { name: "Shown events, CSV" }));
    await waitFor(() => expect(server.callsTo("GET /job-runs/:id/eventlog/export")).toHaveLength(1));
    expect(server.call("GET /job-runs/:id/eventlog/export").query.get("format")).toBe("csv");
    await user.click(within(table).getAllByRole("row")[1]!);
    await user.click(screen.getByRole("button", { name: "This event, CSV" }));
    await waitFor(() => expect(server.callsTo("GET /job-runs/:id/eventlog/export")).toHaveLength(2));
    expect(server.call("GET /job-runs/:id/eventlog/export", 1).query.get("records")).toBe("System:7");
    expect(URL.createObjectURL).toHaveBeenCalled();
  });

  it("makes a file of the whole filter and offers it when the server has checked it", async () => {
    const user = userEvent.setup();
    let polls = 0;
    const FILE = { id: "f1", kind: "jsonl", name: "events.jsonl.gz", status: "checking", size: 5000, events: 3, expiresAt: "2026-12-04T10:00:00Z" };
    const server = installFakeApi(
      routes(TECH, {
        "GET /job-runs/:id/eventlog": (req: { params: Record<string, string> }): Reply => {
          const id = req.params.id ?? "";
          if (id !== "r-file") return ok(id === "r-channels" ? CHANNELS : PAGE);
          polls += 1;
          return ok({ state: "reported", complete: true, kind: "eventlog_query", runStatus: "succeeded", op: "file", sensitive: false, files: [{ ...FILE, status: polls > 1 ? "ready" : "checking" }] });
        },
        "GET /eventlog-files/:id/download": () => ({ status: 200, body: "x" }),
      }),
    );
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    await user.click(screen.getByRole("button", { name: "Make the file" }));
    expect(await screen.findByRole("button", { name: "Download CSV" }, { timeout: 8000 })).toBeInTheDocument();
    expect(ops(server).find((q) => q.op === "file")).toMatchObject({ op: "file", format: "jsonl", channels: ["System", "Application"] });
    await user.click(screen.getByRole("button", { name: "Download CSV" }));
    await waitFor(() => expect(server.callsTo("GET /eventlog-files/:id/download")).toHaveLength(1));
    expect(server.call("GET /eventlog-files/:id/download").query.get("format")).toBe("csv");
  }, 20000);

  it("offers an .evtx only to one who may see sensitive data, as sensitive and without the text", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(ADMIN, {
        "GET /job-runs/:id/eventlog": (req: { params: Record<string, string> }): Reply =>
          ok(req.params.id === "r-file" ? { state: "reported", complete: true, kind: "eventlog_query", runStatus: "succeeded", op: "file", sensitive: true, files: [{ id: "f2", kind: "evtx", name: "x.zip", status: "ready", size: 9000, expiresAt: "2026-12-04T10:00:00Z" }] } : req.params.id === "r-channels" ? CHANNELS : PAGE),
      }),
    );
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    await user.type(screen.getByLabelText("Text"), "abc");
    await user.selectOptions(screen.getByLabelText("File format"), "evtx");
    expect(screen.getByText(/leaves out the text of the search/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Make the file" }));
    await screen.findByRole("button", { name: "Download .evtx (zip)" });
    const q = ops(server).find((x) => x.op === "file");
    expect(q).toMatchObject({ format: "evtx", sensitive: true });
    expect(q?.text).toBeUndefined();
  });

  it("does not offer an .evtx to one who may not see sensitive data", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(TECH));
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    await openAll(user);
    expect(screen.getByRole("option", { name: /\.evtx with its messages \(needs permission/ })).toBeDisabled();
  });
});

describe("one tab, two modes", () => {
  const COLLECTED_EVENT: CollectedLogEvent = { time: "2026-12-03T10:00:00Z", source: "windows.system", level: "error", id: "7034", message: "Service Control Manager event 7034", fields: { provider: "Service Control Manager", record: "7" } };
  const COLLECTED: CollectedLogPage = { items: [COLLECTED_EVENT, { ...COLLECTED_EVENT, source: "windows.system", fields: { provider: "x" }, message: "no record" }], more: false, truncated: false, canSeeSensitive: false, sources: ["windows.system"] };
  const TIMELINE: CollectedLogTimeline = { since: "2026-12-03T08:00:00Z", until: "2026-12-03T11:00:00Z", buckets: [] };

  it("switches between the computer's own logs and the collected ones", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(TECH, { "GET /devices/:id/collected-logs": ok(COLLECTED), "GET /devices/:id/collected-logs/timeline": ok(TIMELINE), "GET /devices/:id/collected-logs/trends": ok({ days: [] }) }));
    renderApp("/devices/d1?tab=eventlog");
    await screen.findByRole("checkbox", { name: "System" });
    expect(screen.queryByRole("tab", { name: "Collected logs" })).not.toBeInTheDocument();
    await user.click(screen.getByRole("radio", { name: "Collected" }));
    expect(await screen.findByRole("list", { name: "Collected log events" })).toBeInTheDocument();
    await user.click(screen.getByRole("radio", { name: "On the computer" }));
    expect(await screen.findByRole("group", { name: "Event log header" })).toBeInTheDocument();
  });

  it("opens a collected event on the computer: the event, and ten minutes either side of it", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(TECH, {
        "GET /devices/:id/collected-logs": ok(COLLECTED),
        "GET /devices/:id/collected-logs/timeline": ok(TIMELINE), "GET /devices/:id/collected-logs/trends": ok({ days: [] }),
        "GET /job-runs/:id/eventlog": (req: { params: Record<string, string> }): Reply => ok(req.params.id === "r-channels" ? CHANNELS : req.params.id === "r-event" ? { ...PAGE, op: "event" } : PAGE),
      }),
    );
    renderApp("/devices/d1?tab=collected");
    const list = await screen.findByRole("list", { name: "Collected log events" });
    // Only an event with a record number can be opened.
    expect(within(list).getAllByRole("button", { name: "Open on the computer" })).toHaveLength(1);
    await user.click(within(list).getByRole("button", { name: "Open on the computer" }));
    await waitFor(() => expect(ops(server).find((q) => q.op === "event")).toEqual({ op: "event", channels: ["System"], record: 7 }));
    const q = await waitFor(() => {
      const f = ops(server).find((x) => x.op === "query" && x.time?.from);
      expect(f).toBeDefined();
      return f!;
    });
    expect(Date.parse(q.time!.to!) - Date.parse(q.time!.from!)).toBe(20 * 60_000);
    expect(q.channels).toEqual(["System"]);
    expect(await screen.findByText("Event 7034, Service Control Manager")).toBeInTheDocument();
  });

  it("says so when the log has moved on", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(TECH, {
        "GET /devices/:id/collected-logs": ok(COLLECTED),
        "GET /devices/:id/collected-logs/timeline": ok(TIMELINE), "GET /devices/:id/collected-logs/trends": ok({ days: [] }),
        "GET /job-runs/:id/eventlog": (req: { params: Record<string, string> }): Reply =>
          ok(req.params.id === "r-channels" ? CHANNELS : req.params.id === "r-event" ? { ...PAGE, op: "event", events: [], errors: [{ code: "not_found", message: "gone" }] } : PAGE),
      }),
    );
    renderApp("/devices/d1?tab=collected");
    await user.click(await screen.findByRole("button", { name: "Open on the computer" }));
    expect(await screen.findByText(/Not found on the computer: it was overwritten or cleared since/)).toBeInTheDocument();
  });

  it("is only the collected logs where the computer cannot be read live", async () => {
    installFakeApi(routes(LOGS_ONLY, { "GET /devices/:id/collected-logs": ok(COLLECTED), "GET /devices/:id/collected-logs/timeline": ok(TIMELINE), "GET /devices/:id/collected-logs/trends": ok({ days: [] }) }));
    renderApp("/devices/d1?tab=eventlog");
    expect(await screen.findByRole("list", { name: "Collected log events" })).toBeInTheDocument();
    expect(screen.queryByRole("radio", { name: "On the computer" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Open on the computer" })).not.toBeInTheDocument();
  });

  it("keeps the Collected logs tab on a Linux computer", async () => {
    installFakeApi(routes(TECH, { "GET /devices/:id/collected-logs": ok({ ...COLLECTED, items: [] }), "GET /devices/:id/collected-logs/timeline": ok(TIMELINE), "GET /devices/:id/collected-logs/trends": ok({ days: [] }) }, TUX));
    renderApp("/devices/d2");
    expect(await screen.findByRole("tab", { name: "Collected logs" })).toBeInTheDocument();
    expect(screen.queryByRole("tab", { name: "Event logs" })).not.toBeInTheDocument();
  });
});

describe("the helpers", () => {
  it("writes IDs as they are typed and splits providers on a semicolon", () => {
    expect(idsToText([{ from: 41 }, { from: 100, to: 200 }], [{ from: 7036 }])).toBe("41, 100-200, -7036");
    expect(providerList(" A, B ; C ;; ")).toEqual(["A, B", "C"]);
    expect(collectedChannel("windows.security")).toBe("Security");
    expect(collectedChannel("linux.journal")).toBeUndefined();
  });
});
