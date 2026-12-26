import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import type { DeviceRoles } from "../../../../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../../../../test/fakeApi";
import { device, history, inventory, metrics } from "../../../../../test/fixtures";
import { renderApp } from "../../../../../test/render";
import type { AdldsInstance, AdldsInstances } from "./types";

const AGENT = {
  version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null,
};
const SERVER = device("d1", "LDS1", { platform: "windows", osDescription: "Windows Server 2025", agent: AGENT });
const ROLES: DeviceRoles = {
  known: true, reportedAt: "2026-11-26T10:00:00Z",
  roles: [{ name: "ad_lds", state: "present", module: "adlds", label: "AD LDS", enabled: true }],
};
const soon = new Date(Date.now() + 10.5 * 24 * 60 * 60 * 1000).toISOString();

const instance = (over: Partial<AdldsInstance>): AdldsInstance => ({
  name: "app1", serviceState: "running", serviceAccount: "NT AUTHORITY\\NetworkService", ldapPort: 50389, sslPort: 50636,
  dataPath: "C:\\data", dataBytes: 2048, logPath: "C:\\log", logBytes: null, directoryRead: "ok", partitions: ["CN=app1,DC=contoso,DC=test"],
  replicaRead: "ok", replicas: ["LDS2.contoso.test"], certificate: { state: "present", subject: "CN=LDS1.contoso.test", expires: soon }, ...over,
});

function show(list: AdldsInstances) {
  installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "adlds.view"] })),
    "GET /devices/:id": ok(SERVER),
    "GET /devices/:id/roles": ok(ROLES),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "GET /devices/:id/defender": fail(404, "not_found", "none"),
    "POST /devices/:id/winmod-read/:action": (req: { params: Record<string, string> }) =>
      ok({ action: req.params.action, takenAt: "2026-11-26T10:00:00Z", stale: false, data: list, refreshing: false, offline: false }),
  } as Parameters<typeof installFakeApi>[0]);
  renderApp("/devices/d1?tab=roles");
}

describe("the AD LDS view", () => {
  it("lists ports, partitions, replicas and a certificate that expires soon", async () => {
    show({ truncated: false, instances: [instance({})] });
    expect(await screen.findByText("CN=app1,DC=contoso,DC=test")).toBeInTheDocument();
    expect(screen.getByText("50636")).toBeInTheDocument();
    expect(screen.getByText("LDS2.contoso.test")).toBeInTheDocument();
    expect(screen.getByText("10 days left")).toBeInTheDocument();
  });

  it("shows a stopped instance without the directory reads, and says when there is no certificate or right to read replicas", async () => {
    show({
      truncated: false,
      instances: [
        instance({ name: "old", serviceState: "stopped", directoryRead: "skipped", partitions: [], replicaRead: "skipped", replicas: [], certificate: { state: "skipped", subject: "", expires: null } }),
        instance({ replicaRead: "unreadable", replicas: [], certificate: { state: "none", subject: "", expires: null } }),
      ],
    });
    expect(await screen.findByText(/The service is not running/)).toBeInTheDocument();
    expect(screen.getByText("No usable certificate")).toBeInTheDocument();
    expect(screen.getByText(/may not read the instance/)).toBeInTheDocument();
    expect(screen.getAllByText("SSL certificate")).toHaveLength(1);
  });

  it("says when the role has no instance", async () => {
    show({ truncated: false, instances: [] });
    expect(await screen.findByText("No instances")).toBeInTheDocument();
  });
});
