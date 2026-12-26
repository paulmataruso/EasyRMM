import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import type { DeviceRoles } from "../../../../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../../../../test/fakeApi";
import { device, history, inventory, metrics } from "../../../../../test/fixtures";
import { renderApp } from "../../../../../test/render";
import type { NpsClientList, NpsEvents, NpsPolicies, NpsStatus } from "./types";

const SERVER = device("d1", "NPS01", {
  platform: "windows", osDescription: "Windows Server 2025",
  agent: { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null },
});
const ROLES: DeviceRoles = { known: true, reportedAt: "2026-11-26T10:00:00Z", roles: [{ name: "nps", state: "present", module: "nps", label: "Network Policy Server", enabled: true }] };
const STATUS: NpsStatus = {
  serviceState: "running", domainJoined: true, registered: false, auditSuccess: false, auditFailure: true, fileLogging: true,
  logFolder: "C:\\Logs", logNewFile: "monthly", discardOnLogFailure: true, sqlLogging: null,
};
const CLIENTS: NpsClientList = { truncated: false, clients: [{ name: "ap-floor1", address: "198.51.100.10", enabled: true, vendor: "RADIUS Standard", requireAuthenticator: false }] };
const POLICIES: NpsPolicies = {
  truncated: false,
  requestPolicies: [{ name: "Forward partners", order: 1, enabled: true, processing: "forward", serverGroup: "Partner RADIUS", conditions: ["User name matches @partner"] }],
  networkPolicies: [{ name: "VPN users", order: 1, enabled: true, access: "grant", conditions: ["User group: CONTOSO\\Domain Users"] }],
  serverGroups: [{ name: "Partner RADIUS", servers: [{ address: "198.51.100.20", authPort: 1812, accountingPort: 1813, priority: 1, weight: 50 }] }],
};
const EVENTS: NpsEvents = {
  auditSuccess: false, auditFailure: true,
  events: [{
    time: "2026-11-26T10:00:00Z", granted: false, user: "CONTOSO\\jsmith", client: "ap-floor1", clientAddress: "192.0.2.14", portType: "Virtual",
    callingStation: "", requestPolicy: "Use Windows authentication for all users", policy: "", authType: "PAP", reasonCode: 16, reason: "The user name or password was wrong.",
  }],
};

describe("the NPS view", () => {
  it("shows clients, policies and denied decisions, and says when auditing or registration is missing", async () => {
    const results: Record<string, unknown> = { "nps.status": STATUS, "nps.clients": CLIENTS, "nps.policies": POLICIES, "nps.events": EVENTS };
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "nps.view"] })),
      "GET /devices/:id": ok(SERVER),
      "GET /devices/:id/roles": ok(ROLES),
      "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
      "GET /devices/:id/metrics": ok(history()),
      "GET /devices/:id/disks": ok({ items: [] }),
      "POST /devices/:id/winmod-read/:action": (req: { params: Record<string, string> }) =>
        ok({ action: req.params.action, takenAt: "2026-11-26T10:00:00Z", stale: false, data: results[req.params.action!], refreshing: false, offline: false }),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices/d1?tab=roles");
    expect(await screen.findByText("The user name or password was wrong.")).toBeInTheDocument();
    expect(screen.getByText("denied")).toBeInTheDocument();
    expect(screen.getByText("ap-floor1", { selector: "td.font-medium" })).toBeInTheDocument();
    expect(screen.getByText("User group: CONTOSO\\Domain Users")).toBeInTheDocument();
    expect(screen.getByText("Sent to Partner RADIUS")).toBeInTheDocument();
    expect(screen.getByText("Not registered in Active Directory")).toBeInTheDocument();
    expect(screen.getByText(/records denied access only/)).toBeInTheDocument();
  });
});
