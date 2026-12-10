import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { act, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { FleetLogEvent, LogOverview } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { RING, eventKey, mergeEvents } from "./LiveTail";

const TECH = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "log.view"] });

const OVERVIEW: LogOverview = {
  since: "2026-11-26T12:00:00Z",
  until: "2026-11-27T12:00:00Z",
  bucket: "hour",
  total: 1200,
  bytes: 90_000,
  series: [
    { time: "2026-11-27T10:00:00Z", level: "error", events: 40 },
    { time: "2026-11-27T10:00:00Z", level: "info", events: 900 },
    { time: "2026-11-27T11:00:00Z", level: "warn", events: 260 },
  ],
  levels: { error: 40, warn: 260, info: 900 },
  sources: [
    { source: "linux.nginx", os: "linux", app: "nginx", events: 700, bytes: 5000, errors: 40, devices: 3 },
    { source: "windows.security", os: "windows", events: 500, bytes: 4000, errors: 0, devices: 2 },
  ],
  apps: [
    { app: "nginx", os: ["linux"], sources: ["linux.nginx"], events: 700, errors: 40, warnings: 100, devices: 3 },
    { app: "iis", os: ["windows"], sources: ["windows.iis"], events: 20, errors: 0, warnings: 20, devices: 1 },
  ],
  devices: [{ deviceId: "d1", name: "WEB-01", events: 900, errors: 40, warnings: 100 }],
  codes: [{ code: "502", events: 40 }],
};

function routes(extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(TECH),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /logs/searches": ok({ items: [] }),
    "GET /logs/overview": ok(OVERVIEW),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

/** A stand-in for the browser's EventSource that the test feeds. */
class FakeEventSource {
  static all: FakeEventSource[] = [];
  static CLOSED = 2;
  readyState = 1;
  onerror: (() => void) | null = null;
  closed = false;
  private handlers = new Map<string, Array<(e: MessageEvent<string>) => void>>();
  constructor(public url: string) {
    FakeEventSource.all.push(this);
  }
  addEventListener(type: string, h: (e: MessageEvent<string>) => void) {
    this.handlers.set(type, [...(this.handlers.get(type) ?? []), h]);
  }
  close() {
    this.closed = true;
    this.readyState = 2;
  }
  emit(type: string, data: unknown) {
    act(() => {
      for (const h of this.handlers.get(type) ?? []) h({ data: JSON.stringify(data) } as MessageEvent<string>);
    });
  }
}

function first(): FakeEventSource {
  const es = FakeEventSource.all[0];
  if (!es) throw new Error("no stream was opened");
  return es;
}

beforeEach(() => {
  FakeEventSource.all = [];
  (globalThis as unknown as { EventSource: unknown }).EventSource = FakeEventSource;
});
afterEach(() => {
  delete (globalThis as unknown as { EventSource?: unknown }).EventSource;
});

function ev(message: string, time: string, extra: Partial<FleetLogEvent> = {}): FleetLogEvent {
  return {
    time, source: "linux.nginx", level: "error", message, id: "error",
    deviceId: "d1", deviceName: "WEB-01", organizationId: "o1", organizationName: "Northwind Traders", siteId: "s1", siteName: "Head office",
    ...extra,
  };
}

describe("the Logging module's overview", () => {
  it("draws what was logged, with the numbers in a table, and links names to a filtered search", async () => {
    installFakeApi(routes());
    renderApp("/logs");
    expect(await screen.findByRole("heading", { name: "Logging", level: 1 })).toBeInTheDocument();
    expect(await screen.findByRole("img", { name: /Events by hour, 1,200 in all/ })).toBeInTheDocument();
    // The chart's numbers, for those who cannot see it.
    const table = screen.getByRole("table", { name: "Events by hour" });
    expect(within(table).getAllByRole("row")).toHaveLength(3);
    expect(screen.getByText("Error 40")).toBeInTheDocument();
    const nginx = screen.getAllByRole("link", { name: "Nginx" })[0] as HTMLElement;
    expect(nginx).toHaveAttribute("href", expect.stringContaining("view=search"));
    expect(nginx).toHaveAttribute("href", expect.stringContaining("app=nginx"));
    expect(screen.getByRole("link", { name: "WEB-01" })).toHaveAttribute("href", expect.stringContaining("deviceId=d1"));
    expect(screen.getByText("502")).toBeInTheDocument();
  });

  it("asks for the scope and filters the tree and the bar hold", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/logs?organizationId=o1&siteId=s1");
    await screen.findByRole("img", { name: /Events by hour/ });
    await user.selectOptions(screen.getByLabelText("Operating system"), "linux");
    await waitFor(() => {
      const last = server.callsTo("GET /logs/overview").at(-1);
      expect(last?.query.get("os")).toBe("linux");
    });
    const last = server.callsTo("GET /logs/overview").at(-1);
    expect(last?.query.get("sites")).toBe("s1");
  });

  it("says so when nothing was logged", async () => {
    installFakeApi(routes({ "GET /logs/overview": ok({ ...OVERVIEW, total: 0, series: [], levels: {}, sources: [], apps: [], devices: [], codes: [] }) }));
    renderApp("/logs");
    expect(await screen.findByText("No logs in this range")).toBeInTheDocument();
  });
});

describe("the Applications and Computers views", () => {
  it("lists what the agents found, with errors and warnings, and a way to search or watch each", async () => {
    installFakeApi(routes());
    renderApp("/logs?view=apps");
    const row = (await screen.findByRole("row", { name: /Nginx/ }));
    expect(within(row).getByText("700")).toBeInTheDocument();
    expect(within(row).getByRole("link", { name: "Search Nginx logs" })).toHaveAttribute("href", expect.stringContaining("app=nginx"));
    expect(within(row).getByRole("link", { name: "Watch Nginx logs live" })).toHaveAttribute("href", expect.stringContaining("view=live"));
    expect(screen.getByText(/Access logs and the output of Docker containers are off/)).toBeInTheDocument();
  });

  it("lists the busiest computers", async () => {
    installFakeApi(routes());
    renderApp("/logs?view=devices");
    const row = await screen.findByRole("row", { name: /WEB-01/ });
    expect(within(row).getByRole("link", { name: "Open WEB-01" })).toHaveAttribute("href", "/devices/d1");
    expect(within(row).getByRole("link", { name: "Watch the logs of WEB-01 live" })).toHaveAttribute("href", expect.stringContaining("deviceId=d1"));
  });
});

describe("the live view", () => {
  it("opens a stream with the filters, shows what arrives and keeps the filters in the address", async () => {
    const server = installFakeApi(routes({ "POST /logs/searches": ok({ id: "lb", status: "done", items: [ev("older", "2026-11-27T11:59:00Z")], total: 1 }), "DELETE /logs/searches/:id": { status: 204, body: undefined } }));
    renderApp("/logs?view=live&organizationId=o1&os=linux&app=nginx&level=error&q=timed");
    await waitFor(() => expect(FakeEventSource.all).toHaveLength(1));
    const es = first();
    const url = new URL(es.url, "http://x");
    expect(url.pathname).toMatch(/\/logs\/stream$/);
    expect(Object.fromEntries(url.searchParams)).toMatchObject({ organizations: "o1", os: "linux", apps: "nginx", levels: "error", q: "timed" });
    es.emit("ready", { followed: 1 });
    expect(await screen.findByText(/Following 1 computer: they send every two seconds/)).toBeInTheDocument();
    es.emit("events", [ev("upstream timed out", "2026-11-27T12:00:01Z")]);
    const list = await screen.findByRole("list", { name: "Live events" });
    expect(within(list).getByText("upstream timed out")).toBeInTheDocument();
    // The look back is shown too, and is not left among the person's searches.
    await waitFor(() => expect(within(list).getByText("older")).toBeInTheDocument());
    await waitFor(() => expect(server.callsTo("DELETE /logs/searches/:id")).toHaveLength(1));
    expect(server.call("POST /logs/searches").body).toMatchObject({ os: "linux", apps: ["nginx"], levels: ["error"], q: "timed", organizations: ["o1"] });
  });

  it("freezes the list on Pause while events keep arriving, and shows them on Resume", async () => {
    const user = userEvent.setup();
    installFakeApi(routes({ "POST /logs/searches": ok({ id: "lb", status: "done", items: [], total: 0 }), "DELETE /logs/searches/:id": { status: 204, body: undefined } }));
    renderApp("/logs?view=live");
    await waitFor(() => expect(FakeEventSource.all).toHaveLength(1));
    const es = first();
    es.emit("events", [ev("first", "2026-11-27T12:00:01Z")]);
    await screen.findByText("first");
    await user.click(screen.getByRole("button", { name: "Pause" }));
    es.emit("events", [ev("second", "2026-11-27T12:00:02Z")]);
    expect(screen.queryByText("second")).not.toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: /Resume \(1 waiting\)/ }));
    expect(await screen.findByText("second")).toBeInTheDocument();
  });

  it("says when events were dropped, and when it cannot connect", async () => {
    installFakeApi(routes({ "POST /logs/searches": ok({ id: "lb", status: "done", items: [], total: 0 }), "DELETE /logs/searches/:id": { status: 204, body: undefined } }));
    renderApp("/logs?view=live");
    await waitFor(() => expect(FakeEventSource.all).toHaveLength(1));
    const es = first();
    es.emit("dropped", { events: 12 });
    expect(await screen.findByText(/12 events were not shown/)).toBeInTheDocument();
    act(() => {
      es.readyState = 2;
      es.onerror?.();
    });
    expect(await screen.findByText(/The live view could not connect/)).toBeInTheDocument();
  });

  it("closes the stream when the view is left", async () => {
    const user = userEvent.setup();
    installFakeApi(routes({ "POST /logs/searches": ok({ id: "lb", status: "done", items: [], total: 0 }), "DELETE /logs/searches/:id": { status: 204, body: undefined } }));
    renderApp("/logs?view=live");
    await waitFor(() => expect(FakeEventSource.all).toHaveLength(1));
    await user.click(screen.getByRole("tab", { name: "Overview" }));
    await waitFor(() => expect(first().closed).toBe(true));
  });
});

describe("the live list", () => {
  it("merges newest first, once each, and keeps at most the ring", () => {
    const a = ev("a", "2026-11-27T12:00:01Z");
    const b = ev("b", "2026-11-27T12:00:03Z");
    const c = ev("c", "2026-11-27T12:00:02Z");
    const merged = mergeEvents([a], [b, c, a]);
    expect(merged.map((e) => e.message)).toEqual(["b", "c", "a"]);
    expect(mergeEvents(merged, [c])).toBe(merged);
    const many = Array.from({ length: RING + 50 }, (_, i) => ev(`m${i}`, new Date(Date.UTC(2026, 10, 27, 12, 0, 0) + i * 1000).toISOString()));
    const ring = mergeEvents([], many);
    expect(ring).toHaveLength(RING);
    expect(ring[0]?.message).toBe(`m${RING + 49}`);
    expect(eventKey(a)).not.toBe(eventKey(b));
  });
});
