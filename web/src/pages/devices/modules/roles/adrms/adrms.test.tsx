import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import type { DeviceRoles } from "../../../../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../../../../test/fakeApi";
import { device, history, inventory, metrics } from "../../../../../test/fixtures";
import { renderApp } from "../../../../../test/render";
import { CERT_WARN_DAYS, daysUntil, problems } from "./health";
import type { AdRmsStatus } from "./types";

const SERVER = device("d1", "RMS1", {
  platform: "windows",
  osDescription: "Windows Server 2025",
  agent: { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null },
});
const ROLES: DeviceRoles = {
  known: true,
  reportedAt: "2026-11-26T10:00:00Z",
  roles: [{ name: "ad_rms", state: "present", module: "ad_rms", label: "AD RMS", enabled: true }],
};
const inDays = (n: number) => new Date(Date.now() + n * 86_400_000 + 3_600_000).toISOString();

const HEALTHY: AdRmsStatus = {
  configured: true,
  intranetLicensingUrl: "http://rms.contoso.test/_wmcs/licensing",
  intranetCertificationUrl: "http://rms.contoso.test/_wmcs/certification",
  extranetLicensingUrl: "",
  extranetCertificationUrl: "",
  scpRegistered: false,
  servers: ["RMS1"],
  database: { kind: "wid", server: "" },
  certificate: { name: "Contoso SLC", expiresAt: inDays(900) },
  appPool: { name: "_DRMSAppPool1", state: "Started" },
  services: [{ name: "MSDRMS", displayName: "AD RMS Logging Service", state: "Running", startType: "Automatic" }],
  events: [],
  notes: [],
};

async function open(data: AdRmsStatus) {
  installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "adrms.view"] })),
    "GET /devices/:id": ok(SERVER),
    "GET /devices/:id/roles": ok(ROLES),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "GET /devices/:id/defender": fail(404, "not_found", "none"),
    "POST /devices/:id/winmod-read/:action": ok({ action: "ad_rms.status", takenAt: "2026-11-26T10:00:00Z", stale: false, data, refreshing: false, offline: false }),
  } as Parameters<typeof installFakeApi>[0]);
  renderApp("/devices/d1?tab=roles");
  await screen.findByRole("region", { name: "AD RMS" });
}

describe("the AD RMS view", () => {
  it("says plainly that a role with no cluster is not configured", async () => {
    await open({ ...HEALTHY, configured: false });
    expect(await screen.findByText("Not configured")).toBeInTheDocument();
    expect(screen.queryByText("Server licensor certificate")).toBeNull();
  });

  it("shows a healthy cluster with its addresses", async () => {
    await open(HEALTHY);
    expect(await screen.findByText("Healthy")).toBeInTheDocument();
    expect(screen.getByText("http://rms.contoso.test/_wmcs/licensing")).toBeInTheDocument();
    expect(screen.getByText("Windows Internal Database")).toBeInTheDocument();
    expect(screen.queryByText(/The certificate ends in/)).toBeNull();
    expect(screen.getByText("AD RMS has logged no warnings or errors.")).toBeInTheDocument();
  });

  it("warns under 60 days and lists what is wrong and what was logged", async () => {
    await open({
      ...HEALTHY,
      certificate: { name: "Contoso SLC", expiresAt: inDays(30) },
      appPool: { name: "_DRMSAppPool1", state: "Stopped" },
      events: [{ time: "2026-11-26T09:00:00Z", id: 189, level: "error", message: "The database cannot be reached." }],
    });
    expect(await screen.findByText("The certificate ends in 30 days")).toBeInTheDocument();
    expect(screen.getByText("Problems")).toBeInTheDocument();
    expect(screen.getByText("The application pool _DRMSAppPool1 is stopped.")).toBeInTheDocument();
    expect(screen.getByText("The database cannot be reached.")).toBeInTheDocument();
  });
});

describe("AD RMS problems", () => {
  const now = new Date("2026-11-26T00:00:00Z");
  it("counts whole days and names an ended certificate, a missing pool and a stopped service", () => {
    expect(daysUntil("2026-11-27T00:00:00Z", now)).toBe(1);
    expect(CERT_WARN_DAYS).toBe(60);
    expect(
      problems(
        {
          ...HEALTHY,
          certificate: { name: "", expiresAt: "2026-11-01T00:00:00Z" },
          appPool: { name: "_DRMSAppPool1", state: "" },
          services: [
            { name: "a", displayName: "Logging", state: "Stopped", startType: "Automatic" },
            { name: "b", displayName: "Manual one", state: "Stopped", startType: "Manual" },
          ],
        },
        now,
      ),
    ).toEqual(["The server licensor certificate has ended.", "The application pool _DRMSAppPool1 is missing.", "The service Logging is stopped."]);
  });
});
