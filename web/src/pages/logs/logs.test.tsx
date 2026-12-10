import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { FleetLogEvent, LogSearch } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { eventSummary } from "../devices/collectedLogsText";
import { buildQuery } from "./LogsPage";

const TECH = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "log.view"] });
const NO_LOGS = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });

function found(message: string, extra: Partial<FleetLogEvent> = {}): FleetLogEvent {
  return {
    time: "2026-11-27T10:00:00Z", source: "windows.security", level: "info", message, id: "4625",
    deviceId: "d1", deviceName: "WEB-01", organizationId: "o1", organizationName: "Northwind Traders", siteId: "s1", siteName: "Head office",
    ...extra,
  };
}

function search(extra: Partial<LogSearch> = {}): LogSearch {
  return {
    id: "s-1", status: "done", query: { since: "2026-11-27T00:00:00Z", until: "2026-11-27T12:00:00Z" },
    startedAt: "2026-11-27T12:00:00Z", finishedAt: "2026-11-27T12:00:03Z", blocksDone: 3, blocksTotal: 3, total: 2, more: false, truncated: false,
    items: [found("Failed sign-in by bob", { fields: { TargetUserName: "bob", IpAddress: "203.0.113.9" } }), found("Sign-in", { id: "4624" })],
    offset: 0, expiresAt: "2026-11-27T13:00:03Z",
    ...extra,
  };
}

function routes(session = TECH, more: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /logs/searches": ok({ items: [] }),
    "GET /logs/overview": ok({ since: "2026-11-26T12:00:00Z", until: "2026-11-27T12:00:00Z", bucket: "hour", total: 0, bytes: 0, series: [], levels: {}, sources: [], apps: [{ app: "nginx", os: ["linux"], sources: ["linux.nginx"], events: 10, errors: 1, warnings: 2, devices: 1 }], devices: [], codes: [] }),
    ...more,
  } as Parameters<typeof installFakeApi>[0];
}

describe("the Logs page", () => {
  it("is for those who hold log.view", async () => {
    installFakeApi(routes(NO_LOGS));
    renderApp("/logs?view=search");
    await screen.findByRole("navigation", { name: "Main" });
    expect(screen.queryByRole("link", { name: "Logging" })).not.toBeInTheDocument();
  });

  it("searches with the filters and shows the events with where they came from, summarised", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(TECH, { "POST /logs/searches": ok(search()) }));
    renderApp("/logs?view=search");
    await user.type(await screen.findByLabelText("Event codes"), "4625, 4740");
    await user.type(screen.getByLabelText("Text"), "bob");
    await user.click(screen.getByRole("button", { name: "More filters" }));
    await user.type(screen.getByLabelText("User"), "bob");
    await user.selectOptions(screen.getByLabelText("Severity"), "warn");
    await user.click(screen.getByRole("button", { name: "Search" }));
    const list = await screen.findByRole("list", { name: "Found events" });
    // A summary line from the template, the device, and its organization and site.
    expect(within(list).getByText("Failed sign-in by bob from 203.0.113.9")).toBeInTheDocument();
    expect(within(list).getAllByText("WEB-01")).toHaveLength(2);
    expect(within(list).getAllByText(/Northwind Traders \/ Head office/)).toHaveLength(2);
    expect(screen.getByText("2 events found")).toBeInTheDocument();
    const body = server.call("POST /logs/searches").body as Record<string, unknown>;
    expect(body).toMatchObject({ codes: ["4625", "4740"], q: "bob", user: "bob", levels: ["warn"] });
    expect(typeof body.since).toBe("string");
    // Exports of what was found.
    expect(screen.getByRole("link", { name: /CSV/ })).toHaveAttribute("href", expect.stringContaining("/logs/searches/s-1/export?format=csv"));
    expect(screen.getByRole("link", { name: /JSON lines/ })).toHaveAttribute("href", expect.stringContaining("format=jsonl"));
  });

  it("searches by operating system and application, offering the applications the collectors found", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(TECH, { "POST /logs/searches": ok(search({ items: [], total: 0 })) }));
    renderApp("/logs?view=search");
    await user.selectOptions(await screen.findByLabelText("Operating system"), "linux");
    await user.selectOptions(await screen.findByLabelText("Application"), "nginx");
    await user.click(screen.getByRole("button", { name: "Search" }));
    await screen.findByText("No events match");
    expect(server.call("POST /logs/searches").body).toMatchObject({ os: "linux", apps: ["nginx"] });
  });

  it("says on an event that EasyRMM made the change itself, as the computer's tab does", async () => {
    const user = userEvent.setup();
    const own = found("Audit policy changed", {
      id: "4719", cause: "EasyRMM changed a Group Policy object that sets audit policy",
    });
    installFakeApi(routes(TECH, { "POST /logs/searches": ok(search({ items: [own, found("Audit policy changed", { id: "4719" })], total: 2 })) }));
    renderApp("/logs?view=search");
    await user.click(await screen.findByRole("button", { name: "Search" }));
    const list = await screen.findByRole("list", { name: "Found events" });
    expect(within(list).getAllByText(/Made by EasyRMM/)).toHaveLength(1);
    expect(within(list).getByText("Made by EasyRMM: EasyRMM changed a Group Policy object that sets audit policy")).toBeInTheDocument();
  });

  it("narrows the search by the tree's scope", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(TECH, { "POST /logs/searches": ok(search({ items: [], total: 0 })) }));
    renderApp("/logs?view=search&organizationId=o1&siteId=s1");
    await user.click(await screen.findByRole("button", { name: "Search" }));
    await screen.findByText("No events match");
    expect((server.call("POST /logs/searches").body as { sites: string[] }).sites).toEqual(["s1"]);
  });

  it("shows a search that runs on in the background, with its progress, and the finished one when it ends", async () => {
    const user = userEvent.setup();
    let polls = 0;
    const server = installFakeApi(
      routes(TECH, {
        "POST /logs/searches": ok(search({ id: "s-2", status: "running", blocksDone: 10, blocksTotal: 400, reached: "2026-11-26T08:00:00Z", items: [], total: 0 })),
        "GET /logs/searches/:id": () => ok(++polls < 2 ? search({ id: "s-2", status: "running", blocksDone: 200, blocksTotal: 400, items: [], total: 0 }) : search({ id: "s-2" })),
        "DELETE /logs/searches/:id": { status: 204, body: undefined },
      }),
    );
    renderApp("/logs?view=search");
    await user.click(await screen.findByRole("button", { name: "Search" }));
    expect(await screen.findByText("Still searching")).toBeInTheDocument();
    expect(screen.getByText(/10 of 400 blocks opened/)).toBeInTheDocument();
    expect(screen.getByRole("progressbar", { name: "Search progress" })).toHaveAttribute("value", "10");
    await waitFor(() => expect(screen.getByRole("list", { name: "Found events" })).toBeInTheDocument(), { timeout: 8_000 });
    expect(server.callsTo("GET /logs/searches/:id").length).toBeGreaterThanOrEqual(2);
  }, 15_000);

  it("lists the person's searches, opens one, stops and deletes", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(TECH, {
        "GET /logs/searches": ok({ items: [search({ id: "s-3", total: 7, items: [] }), search({ id: "s-4", status: "running", blocksDone: 4, blocksTotal: 9, items: [], total: 0 })] }),
        "GET /logs/searches/:id": ok(search({ id: "s-3" })),
        "DELETE /logs/searches/:id": { status: 204, body: undefined },
      }),
    );
    renderApp("/logs?view=search");
    const list = await screen.findByRole("list", { name: "Your searches" });
    expect(within(list).getByText("7 events")).toBeInTheDocument();
    expect(within(list).getByText("4 of 9 blocks")).toBeInTheDocument();
    await user.click(within(list).getByRole("button", { name: "Open" }));
    await screen.findByRole("list", { name: "Found events" });
    await user.click(within(list).getByRole("button", { name: /^Stop the search of/ }));
    await waitFor(() => expect(server.callsTo("DELETE /logs/searches/:id")).toHaveLength(1));
    expect(server.call("DELETE /logs/searches/:id").path).toBe("/logs/searches/s-4");
  });

  it("says when too many searches run, the range is bad, or the log store is down", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(TECH, { "POST /logs/searches": fail(429, "searches_running", "Two searches are already running.") }));
    renderApp("/logs?view=search");
    await user.selectOptions(await screen.findByLabelText("Time"), "custom");
    await user.click(screen.getByRole("button", { name: "Search" }));
    expect(screen.getByText("Choose a start for the range.")).toBeInTheDocument();
    await user.selectOptions(screen.getByLabelText("Time"), "24h");
    await user.click(screen.getByRole("button", { name: "Search" }));
    expect(await screen.findByText(/Two searches are already running/)).toBeInTheDocument();
    server.on("POST /logs/searches", fail(503, "logs_unavailable", "down"));
    await user.click(screen.getByRole("button", { name: "Search" }));
    expect(await screen.findByText("The log store is not available")).toBeInTheDocument();
  });
});

describe("what the search sends", () => {
  const scope = { organizationId: "", siteId: "", deviceId: "" };
  const form = { span: "1h", from: "", to: "", source: "", os: "", app: "", level: "", codes: "", user: "", address: "", process: "", hash: "", service: "", q: "" };

  it("takes the narrowest scope, trims, and splits codes", () => {
    const now = new Date("2026-11-27T12:00:00Z");
    const q = buildQuery({ ...form, codes: "4625 4740,7045", q: "  bob ", source: "windows.security" }, { organizationId: "o1", siteId: "s1", deviceId: "d1" }, now);
    expect(q).toEqual({ since: "2026-11-27T11:00:00.000Z", until: "2026-11-27T12:00:00.000Z", devices: ["d1"], sources: ["windows.security"], codes: ["4625", "4740", "7045"], q: "bob" });
    expect(buildQuery(form, { ...scope, organizationId: "o1" }, now)).toMatchObject({ organizations: ["o1"] });
    expect(buildQuery({ ...form, os: "linux", app: "nginx" }, scope, now)).toMatchObject({ os: "linux", apps: ["nginx"] });
    expect(buildQuery({ ...form, span: "custom", from: "2026-11-27T10:00", to: "2026-11-27T09:00" }, scope, now)).toBe("The range must start before it ends.");
  });
});

describe("event summaries", () => {
  it("fills a template for the IDs it knows and keeps the message for the rest", () => {
    const fields = { TargetUserName: "alice", TargetDomainName: "CONTOSO", IpAddress: "10.0.0.5", LogonType: "10" };
    expect(eventSummary({ source: "windows.security", id: "4624", message: "x", fields })).toBe("Sign-in by CONTOSO\\alice from 10.0.0.5, type remote desktop");
    expect(eventSummary({ source: "windows.security", id: "4740", message: "x", fields: { TargetUserName: "bob" } })).toBe("The account bob was locked out");
    expect(eventSummary({ source: "windows.security", id: "9999", message: "Something else" })).toBe("Something else");
    // Linux events have their message.
    expect(eventSummary({ source: "linux.auth", id: "4624", message: "sshd line" })).toBe("sshd line");
    // A computer account is named without its domain, and no account is said so.
    expect(eventSummary({ source: "windows.security", id: "4634", message: "x", fields: { TargetUserName: "HOST$", TargetDomainName: "CONTOSO" } })).toBe("Sign-out of HOST$");
    expect(eventSummary({ source: "windows.security", id: "4625", message: "x" })).toBe("Failed sign-in by an account the event does not name");
  });
});
