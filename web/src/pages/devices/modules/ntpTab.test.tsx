import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { NtpDeviceTime } from "../../../api/ntp";
import type { NtpStatus } from "../../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../../test/fakeApi";
import { device } from "../../../test/fixtures";
import { renderApp } from "../../../test/render";

// A Windows computer's Time tab (ADR-0086, amendment 1): the offset, the policy that covers it, and the domain guard
// on a manual time source.

const AGENT = { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const WIN = device("d1", "WIN-1", { platform: "windows", osDescription: "Windows 11", agent: AGENT });
const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "device.configure"] });

const STATUS: NtpStatus = {
  timezone: { id: "UTC", displayName: "(UTC) Coordinated Universal Time", standardName: "UTC", utcOffset: "00:00:00", daylightName: "UTC", supportsDst: false, isDst: false },
  service: { state: "Running", source: "dc01.corp.example", lastSync: "2026-11-01T10:00:00Z", lastSyncError: null, offsetMs: 12500, stratum: 3 },
  config: { ntpServer: "time.windows.com,0x9", type: "NT5DS" },
  peers: [],
  domain: { joined: true, role: 3, isPdc: false },
  systemTimeUtc: "2026-11-01T10:00:00Z",
};

const TIME: NtpDeviceTime = {
  id: "d1", name: "WIN-1", platform: "windows", siteName: "HQ", groupName: "", online: true, policy: "site",
  verdict: { status: "blocked", needZone: false, needServers: false, skip: "domain" },
  state: { platform: "windows", known: true, takenAt: "2026-11-01T10:00:00Z", timezone: "UTC", servers: ["time.windows.com"], source: "dc01", offsetMs: 12500, synchronized: true, service: "Running", guarded: true, domain: "Domain member", detail: "" },
  skew: null, attempts: 0, lastApplyAt: null, note: "", policyServers: "a.example", policyTimezone: "", allowDomain: false,
};

function routes(status: NtpStatus = STATUS) {
  return {
    ...baseRoutes(ADMIN),
    ...unreportedRoutes(),
    "GET /devices/:id": ok(WIN),
    "GET /devices/:id/time": ok(TIME),
    "POST /devices/:id/winmod-read/:action": ok({ action: "ntp.status", takenAt: "2026-11-01T10:00:00Z", stale: false, data: status, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": ok({ jobId: "j", runId: "r1", action: "ntp.set_ntp_server", status: "queued", expiresAt: "2026-11-01T11:00:00Z" }),
    "GET /winmod/runs/:id": ok({ runId: "r1", deviceId: "d1", action: "ntp.set_ntp_server", version: 1, status: "succeeded", finishedAt: "2026-11-01T10:00:05Z", ok: true, data: { summary: "NTP server configured" } }),
  } as Parameters<typeof installFakeApi>[0];
}

describe("a Windows computer's Time tab", () => {
  it("shows the offset, the domain and the policy against the computer", async () => {
    installFakeApi(routes());
    renderApp("/devices/d1?tab=ntp");
    expect(await screen.findByText("12.5 s")).toBeInTheDocument();
    expect(screen.getByText("Domain member")).toBeInTheDocument();
    expect(await screen.findByText("Needs a decision")).toBeInTheDocument();
    expect(screen.getByText(/takes its time from the domain/)).toBeInTheDocument();
  });

  it("makes a domain member's manual source wait for the person's confirmation", async () => {
    const user = userEvent.setup();
    const api = installFakeApi(routes());
    renderApp("/devices/d1?tab=ntp");
    const config = (await screen.findByRole("heading", { name: "Configuration", level: 2 })).closest("section") as HTMLElement;
    await user.click(within(config).getByRole("button", { name: "Change" }));
    const dialog = within(await screen.findByRole("dialog"));
    const set = dialog.getByRole("button", { name: "Set NTP server" });
    expect(set).toBeDisabled();
    expect(dialog.getByText("This computer is in a domain")).toBeInTheDocument();
    await user.click(dialog.getByRole("checkbox", { name: "Set it anyway" }));
    expect(set).toBeEnabled();
    await user.click(set);
    await waitFor(() => expect(api.callsTo("POST /devices/:id/winmod/:action").length).toBe(1));
    expect(api.callsTo("POST /devices/:id/winmod/:action")[0]!.body).toEqual({ params: { server: "time.windows.com,0x9", syncType: "NT5DS", confirmDomain: true } });
  });

  it("asks for no confirmation on a computer outside a domain, and sends none", async () => {
    const user = userEvent.setup();
    const api = installFakeApi(routes({ ...STATUS, domain: { joined: false, role: 0, isPdc: false } }));
    renderApp("/devices/d1?tab=ntp");
    const config = (await screen.findByRole("heading", { name: "Configuration", level: 2 })).closest("section") as HTMLElement;
    await user.click(within(config).getByRole("button", { name: "Change" }));
    const dialog = within(await screen.findByRole("dialog"));
    expect(dialog.queryByText("This computer is in a domain")).not.toBeInTheDocument();
    await user.click(dialog.getByRole("button", { name: "Set NTP server" }));
    await waitFor(() => expect(api.callsTo("POST /devices/:id/winmod/:action").length).toBe(1));
    expect(api.callsTo("POST /devices/:id/winmod/:action")[0]!.body).toEqual({ params: { server: "time.windows.com,0x9", syncType: "NT5DS" } });
  });

  it("lets the PDC emulator set its source without a confirmation", async () => {
    const user = userEvent.setup();
    installFakeApi(routes({ ...STATUS, domain: { joined: true, role: 5, isPdc: true } }));
    renderApp("/devices/d1?tab=ntp");
    const config = (await screen.findByRole("heading", { name: "Configuration", level: 2 })).closest("section") as HTMLElement;
    await user.click(within(config).getByRole("button", { name: "Change" }));
    const dialog = within(await screen.findByRole("dialog"));
    expect(dialog.queryByText("This computer is in a domain")).not.toBeInTheDocument();
    expect(dialog.getByRole("button", { name: "Set NTP server" })).toBeEnabled();
  });
});
