import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { NtpBulkResult, NtpDeviceTime, NtpFleet, NtpFleetDevice, NtpPolicy } from "../../api/ntp";
import { baseRoutes, fail, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device, org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { bulkText, offsetText, skewText, STATUS, verdictText } from "./timeText";

const NOW = "2026-12-12T08:00:00Z";

const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "device.configure", "monitoring.view"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });

function state(extra: Partial<NtpFleetDevice["state"]> = {}): NtpFleetDevice["state"] {
  return {
    platform: "windows", known: true, takenAt: new Date().toISOString(), timezone: "UTC", servers: ["time.windows.com"], source: "time.windows.com", offsetMs: 12.5,
    synchronized: true, service: "Running", guarded: false, domain: "", detail: "", ...extra,
  };
}

function fleetDevice(id: string, name: string, extra: Partial<NtpFleetDevice> = {}): NtpFleetDevice {
  return {
    id, name, platform: "windows", siteName: "Head office", groupName: "", online: true, policy: "organization",
    verdict: { status: "compliant", needZone: false, needServers: false }, state: state(), skew: null, attempts: 0, lastApplyAt: null, note: "", ...extra,
  };
}

const DEVICES: NtpFleetDevice[] = [
  fleetDevice("d1", "WIN-OK"),
  fleetDevice("d2", "WIN-DRIFT", { verdict: { status: "drift", needZone: true, needServers: false }, state: state({ timezone: "Pacific Standard Time" }) }),
  fleetDevice("d3", "LIN-SKEW", {
    platform: "linux", skew: { refusals: 31, firstAt: "2026-12-12T06:00:00Z", lastAt: new Date().toISOString(), seconds: -7200 },
    state: state({ platform: "linux", known: false, servers: null }), verdict: { status: "unknown", needZone: false, needServers: false },
  }),
  fleetDevice("d4", "WIN-DOMAIN", {
    verdict: { status: "blocked", needZone: false, needServers: false, skip: "domain" }, state: state({ guarded: true, domain: "Domain member" }),
  }),
];

const FLEET: NtpFleet = { devices: DEVICES, counts: { compliant: 1, drift: 1, unknown: 1, blocked: 1 }, truncated: false };

const POLICY: NtpPolicy = {
  id: "p1", scope: "organization", organizationId: "o1", siteId: null, groupId: null, deviceId: null, targetName: "Northwind Traders",
  ntpServers: "time.cloudflare.com", windowsTimezone: "UTC", linuxTimezone: "UTC", allowDomain: false, enabled: true, updatedBy: "a@example.com",
  createdAt: NOW, updatedAt: NOW, canEdit: true,
};

function routes(session: ReturnType<typeof sessionView>, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    ...unreportedRoutes(),
    "GET /patching": ok({ configured: false }),
    "GET /patching/scope": ok({ organizationId: "o1", organizationName: "Northwind Traders", siteId: null, siteName: "", devices: 0, byPlatform: [], skipped: [], canManage: false }),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /organizations/:id": ok(org("o1", "Northwind Traders")),
    "GET /sites/:id": ok(site("s1", "o1", "Head office")),
    "GET /organizations/:id/sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /audit": ok({ items: [] }),
    "GET /ntp/fleet": ok(FLEET),
    "POST /ntp/read": ok({ started: 0, computers: 0, skipped: {} }),
    "GET /ntp/policies": ok({ items: [POLICY] }),
    "GET /alert-policies": ok({ items: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("the words", () => {
  it("says how far a clock is off", () => {
    expect(offsetText(null)).toBe("—");
    expect(offsetText(3.21)).toBe("3.2 ms");
    expect(offsetText(-250)).toBe("250 ms");
    expect(offsetText(4500)).toBe("4.5 s");
    expect(offsetText(-3_600_000)).toBe("1 h");
  });

  it("says what differs and why the server leaves it", () => {
    expect(verdictText({ status: "drift", needZone: true, needServers: true }).startsWith("Time zone and time servers differ")).toBe(true);
    expect(verdictText({ status: "failing", needZone: false, needServers: true }, 3)).toContain("after 3 tries");
    expect(verdictText({ status: "blocked", needZone: false, needServers: false, skip: "domain" })).toContain("takes its time from the domain");
    expect(verdictText({ status: "blocked", needZone: false, needServers: false, skip: "unsupported" })).toContain("chrony");
    expect(verdictText({ status: "none", needZone: false, needServers: false })).toBe("");
    for (const s of Object.values(STATUS)) expect(s.label).not.toBe("");
  });

  it("names a refused clock only while it is recent", () => {
    const skew = { refusals: 1, firstAt: NOW, lastAt: NOW, seconds: -7200 };
    const at = new Date(NOW).getTime();
    expect(skewText({ skew }, at + 60_000)).toBe("Clock 2 h behind the server's; 1 request refused");
    expect(skewText({ skew: { ...skew, seconds: 90 } }, at + 60_000)).toContain("ahead of");
    expect(skewText({ skew }, at + 3 * 3_600_000)).toBeNull();
    expect(skewText({ skew: null })).toBeNull();
  });

  it("says what a bulk call did", () => {
    const r: NtpBulkResult = { started: 3, computers: 5, skipped: { offline: 1, domain: 1 } };
    expect(bulkText("Started setting the time", r)).toBe("Started setting the time on 3 computers (1 offline, 1 left to a person (domain)).");
    expect(bulkText("Read", { started: 1, computers: 1, skipped: {} })).toBe("Read on 1 computer.");
  });
});

describe("the Time tab of an organization", () => {
  it("shows the policy, the counts and each computer against its policy", async () => {
    installFakeApi(routes(ADMIN));
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("time.cloudflare.com")).toBeInTheDocument();
    const table = within(await main.findByRole("table", { name: "Computers and their time" }));
    expect(table.getByText("WIN-OK")).toBeInTheDocument();
    expect(table.getByText("In step")).toBeInTheDocument();
    expect(table.getByText("Differs")).toBeInTheDocument();
    expect(table.getByText("Needs a decision")).toBeInTheDocument();
    expect(table.getByText("Not read yet")).toBeInTheDocument();
    expect(table.getByText("Clock 2 h behind the server's; 31 requests refused")).toBeInTheDocument();
    expect(table.getByText("Domain member")).toBeInTheDocument();
    expect(table.getByText("WIN-DRIFT").closest("a")).toHaveAttribute("href", "/devices/d2?tab=ntp");
  });

  it("filters to what needs attention and to the refused clocks", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(ADMIN));
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    await main.findByRole("table", { name: "Computers and their time" });
    await user.click(main.getByRole("radio", { name: "Needs attention" }));
    expect(main.queryByText("WIN-OK")).not.toBeInTheDocument();
    expect(main.getByText("WIN-DRIFT")).toBeInTheDocument();
    expect(main.getByText("WIN-DOMAIN")).toBeInTheDocument();
    await user.click(main.getByRole("radio", { name: "Clock refused" }));
    expect(main.queryByText("WIN-DRIFT")).not.toBeInTheDocument();
    expect(main.getByText("LIN-SKEW")).toBeInTheDocument();
  });

  it("applies now and reads, for the organization", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(ADMIN, { "POST /ntp/apply": ok({ started: 2, computers: 4, skipped: { domain: 1, offline: 1 } }), "POST /ntp/read": ok({ started: 1, computers: 4, skipped: {} }) }));
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Apply now" }));
    await waitFor(() => expect(server.calls.some((c) => c.path === "/ntp/apply")).toBe(true));
    expect(server.call("POST /ntp/apply").body).toEqual({ organizationId: "o1" });
    expect(await screen.findByText(/Started setting the time on 2 computers/)).toBeInTheDocument();
  });

  it("reads what it shows by itself, once, when a computer has no report", async () => {
    const server = installFakeApi(routes(ADMIN, { "POST /ntp/read": ok({ started: 1, computers: 4, skipped: {} }) }));
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    await main.findByRole("table", { name: "Computers and their time" });
    await waitFor(() => expect(server.calls.filter((c) => c.path === "/ntp/read")).toHaveLength(1));
    expect(server.call("POST /ntp/read").body).toEqual({ organizationId: "o1" });
    expect(main.queryByRole("button", { name: /^Read/ })).not.toBeInTheDocument();
  });

  it("does not read when every computer was read lately", async () => {
    const fresh = { ...FLEET, devices: FLEET.devices.map((d) => ({ ...d, state: { ...d.state, known: true, takenAt: new Date().toISOString() } })) };
    const server = installFakeApi(routes(ADMIN, { "GET /ntp/fleet": ok(fresh) }));
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    await main.findByRole("table", { name: "Computers and their time" });
    expect(server.calls.some((c) => c.path === "/ntp/read")).toBe(false);
  });

  it("edits the policy of the organization", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(ADMIN, { "PATCH /ntp/policies/:id": ok({ ...POLICY, ntpServers: "a.example b.example" }) }));
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Edit policy" }));
    const dialog = within(await screen.findByRole("dialog"));
    const servers = dialog.getByLabelText("Time servers");
    await user.clear(servers);
    await user.type(servers, "a.example b.example");
    await user.click(dialog.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.calls.some((c) => c.method === "PATCH")).toBe(true));
    const call = server.call("PATCH /ntp/policies/:id");
    expect(call.path).toBe("/ntp/policies/p1");
    expect(call.body).toMatchObject({ ntpServers: "a.example b.example", windowsTimezone: "UTC", linuxTimezone: "UTC", allowDomain: false, enabled: true });
    expect(call.body).not.toHaveProperty("targetId");
  });

  it("adds a policy where there is none, and asks for the domain confirmation in words", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(ADMIN, { "GET /ntp/policies": ok({ items: [] }), "POST /ntp/policies": ok({ ...POLICY, id: "p2" }) }));
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Add a policy" }));
    const dialog = within(await screen.findByRole("dialog"));
    await user.click(dialog.getByRole("button", { name: "Add policy" }));
    expect(await dialog.findByText("Set the time servers, a time zone, or both.")).toBeInTheDocument();
    expect(server.calls.some((c) => c.method === "POST" && c.path === "/ntp/policies")).toBe(false);
    const confirm = dialog.getByRole("checkbox", { name: /Set the time servers on domain members/ });
    expect(confirm).toBeDisabled();
    await user.type(dialog.getByLabelText("Time servers"), "Time.Example.com");
    await user.click(confirm);
    expect(await dialog.findByText("This changes how the domain keeps time")).toBeInTheDocument();
    await user.click(dialog.getByRole("button", { name: "Add policy" }));
    await waitFor(() => expect(server.calls.some((c) => c.method === "POST" && c.path === "/ntp/policies")).toBe(true));
    expect(server.call("POST /ntp/policies").body).toMatchObject({ scope: "organization", targetId: "o1", ntpServers: "Time.Example.com", allowDomain: true });
  });

  it("shows a refusal from the server in the form", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes(ADMIN, {
        "GET /ntp/policies": ok({ items: [] }),
        "POST /ntp/policies": fail(422, "invalid", "Check the form.", { ntpServers: "Give up to 8 host names or addresses, separated by spaces." }),
      }),
    );
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Add a policy" }));
    const dialog = within(await screen.findByRole("dialog"));
    await user.type(dialog.getByLabelText("Time servers"), "bad;name");
    await user.click(dialog.getByRole("button", { name: "Add policy" }));
    expect(await dialog.findByText("Give up to 8 host names or addresses, separated by spaces.")).toBeInTheDocument();
  });

  it("removes the policy after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(ADMIN, { "DELETE /ntp/policies/:id": { status: 204 } }));
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: "Edit policy" }));
    await user.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Remove" }));
    expect(await screen.findByText(/Nothing sets them back/)).toBeInTheDocument();
    await user.click(within(screen.getAllByRole("dialog").at(-1)!).getByRole("button", { name: "Remove" }));
    await waitFor(() => expect(server.calls.some((c) => c.method === "DELETE")).toBe(true));
    expect(server.call("DELETE /ntp/policies/:id").path).toBe("/ntp/policies/p1");
  });

  it("adds the clock alerts as alert policies", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(ADMIN, { "POST /alert-policies": (req: { body: unknown }) => ({ status: 201, body: { id: "a1", name: (req.body as { name: string }).name, kind: "ntp_clock_drift", enabled: true } }) }),
    );
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    const buttons = await main.findAllByRole("button", { name: "Add the alert" });
    expect(buttons).toHaveLength(2);
    await user.click(buttons[0]!);
    await waitFor(() => expect(server.calls.some((c) => c.path === "/alert-policies" && c.method === "POST")).toBe(true));
    expect(server.call("POST /alert-policies").body).toMatchObject({ organizationId: "o1", kind: "ntp_clock_drift", threshold: 10, severity: "warning", enabled: true });
  });

  it("shows a viewer the state but no way to change it", async () => {
    installFakeApi(routes(VIEWER));
    renderApp("/organizations/o1?tab=time");
    const main = within(await screen.findByRole("main"));
    await main.findByRole("table", { name: "Computers and their time" });
    expect(main.queryByRole("button", { name: "Edit policy" })).not.toBeInTheDocument();
    expect(main.queryByRole("button", { name: "Apply now" })).not.toBeInTheDocument();
    expect(main.queryByRole("button", { name: "Add the alert" })).not.toBeInTheDocument();
  });

  it("says so when there are no computers", async () => {
    installFakeApi(routes(ADMIN, { "GET /ntp/fleet": ok({ devices: [], counts: {}, truncated: false }) }));
    renderApp("/organizations/o1?tab=time");
    expect(await screen.findByText("No computers here")).toBeInTheDocument();
  });

  it("opens at a site with the site's own scope", async () => {
    const server = installFakeApi(routes(ADMIN));
    renderApp("/sites/s1?tab=time");
    const main = within(await screen.findByRole("main"));
    await main.findByRole("table", { name: "Computers and their time" });
    expect(server.calls.some((c) => c.path === "/ntp/fleet" && c.query.get("siteId") === "s1")).toBe(true);
    expect(main.getByRole("button", { name: "Add a policy" })).toBeInTheDocument();
  });
});

const LINUX = device("d9", "LIN-1", {
  platform: "linux", osDescription: "Debian 12",
  agent: { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: NOW, enrolledAt: NOW, update: null, accepts: null, powerShell7: null },
});

describe("a Linux computer's Time tab", () => {
  const known: NtpDeviceTime = {
    ...fleetDevice("d9", "LIN-1", {
      platform: "linux", verdict: { status: "drift", needZone: false, needServers: true },
      state: state({ platform: "linux", timezone: "Europe/Berlin", servers: ["old.example"], service: "chrony", source: "ntp.example", offsetMs: -1.25 }),
      lastApplyAt: NOW, note: "unsupported_time_service: no chrony here",
    }),
    policyServers: "a.example", policyTimezone: "Europe/Berlin", allowDomain: false,
  };

  function linuxRoutes(session = ADMIN, time: NtpDeviceTime = known, extra: Record<string, unknown> = {}) {
    return { ...routes(session), "GET /devices/:id": ok(LINUX), "GET /devices/:id/time": ok(time), ...extra } as Parameters<typeof installFakeApi>[0];
  }

  it("shows what the computer reported and the policy against it", async () => {
    installFakeApi(linuxRoutes());
    renderApp("/devices/d9?tab=ntp");
    expect((await screen.findAllByText("Europe/Berlin")).length).toBeGreaterThan(1); // in the policy and in what the computer reported
    expect(screen.getByText("chrony")).toBeInTheDocument();
    expect(screen.getByText("ntp.example")).toBeInTheDocument();
    expect(screen.getByText("1.3 ms")).toBeInTheDocument();
    expect(screen.getByText("old.example")).toBeInTheDocument();
    expect(screen.getByText("Differs")).toBeInTheDocument();
    expect(screen.getByText("unsupported_time_service: no chrony here")).toBeInTheDocument();
  });

  it("tells the person when the server is refusing the computer", async () => {
    installFakeApi(linuxRoutes(ADMIN, { ...known, skew: { refusals: 9, firstAt: NOW, lastAt: new Date().toISOString(), seconds: 3600 } }));
    renderApp("/devices/d9?tab=ntp");
    expect(await screen.findByText("The server refuses this computer's requests")).toBeInTheDocument();
    expect(screen.getByText(/Clock 1 h ahead of the server's; 9 requests refused/)).toBeInTheDocument();
  });

  it("reads the computer by itself when it has not been read", async () => {
    const unread: NtpDeviceTime = { ...known, state: state({ platform: "linux", known: false }), verdict: { status: "unknown", needZone: false, needServers: false } };
    const server = installFakeApi(linuxRoutes(ADMIN, unread, { "POST /devices/:id/time/read": { status: 202, body: { id: "j1" } } }));
    renderApp("/devices/d9?tab=ntp");
    expect(await screen.findByText("Reading this computer's time.")).toBeInTheDocument();
    await waitFor(() => expect(server.calls.filter((c) => c.path === "/devices/d9/time/read")).toHaveLength(1));
    expect(screen.queryByRole("button", { name: /Read/ })).not.toBeInTheDocument();
  });

  it("does not read a report that is fresh, and reads an old one", async () => {
    const fresh = installFakeApi(linuxRoutes());
    renderApp("/devices/d9?tab=ntp");
    await screen.findByText("chrony");
    expect(fresh.calls.some((c) => c.path === "/devices/d9/time/read")).toBe(false);
  });

  it("reads a report older than two minutes", async () => {
    const old: NtpDeviceTime = { ...known, state: { ...known.state, takenAt: new Date(Date.now() - 10 * 60_000).toISOString() } };
    const server = installFakeApi(linuxRoutes(ADMIN, old, { "POST /devices/:id/time/read": { status: 202, body: { id: "j1" } } }));
    renderApp("/devices/d9?tab=ntp");
    await screen.findByText("chrony");
    await waitFor(() => expect(server.calls.filter((c) => c.path === "/devices/d9/time/read")).toHaveLength(1));
  });

  it("sets the servers and the zone by hand", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(linuxRoutes(ADMIN, known, { "POST /devices/:id/time/linux": { status: 202, body: { id: "j2" } } }));
    renderApp("/devices/d9?tab=ntp");
    await user.click(await screen.findByRole("button", { name: "Change" }));
    const dialog = within(await screen.findByRole("dialog"));
    const servers = dialog.getByLabelText("Time servers");
    expect(servers).toHaveValue("old.example");
    await user.clear(servers);
    await user.type(servers, "a.example b.example");
    await user.click(dialog.getByRole("button", { name: "Set" }));
    await waitFor(() => expect(server.calls.some((c) => c.path === "/devices/d9/time/linux")).toBe(true));
    expect(server.call("POST /devices/:id/time/linux").body).toEqual({ ntpServers: "a.example b.example", timezone: "Europe/Berlin" });
  });

  it("gives a viewer no way to change it", async () => {
    installFakeApi(linuxRoutes(VIEWER));
    renderApp("/devices/d9?tab=ntp");
    await screen.findByText("chrony");
    expect(screen.queryByRole("button", { name: "Change" })).not.toBeInTheDocument();
  });

  it("says when there is no policy", async () => {
    installFakeApi(linuxRoutes(ADMIN, { ...known, policy: "", verdict: { status: "none", needZone: false, needServers: false }, policyServers: "", policyTimezone: "", note: "" }));
    renderApp("/devices/d9?tab=ntp");
    expect(await screen.findByText(/No time policy covers this computer/)).toBeInTheDocument();
  });
});
