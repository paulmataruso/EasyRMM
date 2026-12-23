import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import type { Device } from "../../../../../api/types";
import { renderWithProviders } from "../../../../../test/render";
import { HYPERV_SECTIONS } from "../sections";
import type { HvStatus } from "../types";
import { ClusterSection } from "./ClusterSection";
import type { ClusterStatus } from "./types";

const HOST = device("d1", "NODE1", { platform: "windows" });
const SESSION = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view"] });

const CLUSTER: ClusterStatus = {
  state: "ok",
  localNode: "NODE1",
  name: "CL1",
  nodes: [{ name: "NODE1", state: "up" }, { name: "NODE2", state: "paused" }, { name: "NODE3", state: "down" }],
  volumes: [{ id: "v1", name: "Cluster Disk 1", path: "C:\\ClusterStorage\\Volume1", sizeBytes: null, freeBytes: null, ownerNode: "NODE1", state: "offline", redirected: null }],
  roles: [{ groupId: "g1", vmId: "vm-1", name: "web", ownerNode: "NODE1", state: "online" }, { groupId: "g2", vmId: "vm-2", name: "db", ownerNode: "NODE2", state: "failed" }],
  cauRunning: null,
  truncated: false,
};

function install(data: ClusterStatus) {
  const other = device("d2", "NODE2", { platform: "windows", hostname: "NODE2", agent: {} as Device["agent"] });
  installFakeApi({
    ...baseRoutes(SESSION),
    "GET /devices": (req: FakeRequest) => ok({ items: req.query.get("q") === "node2" ? [other] : [], next: null }),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) => ok({ action: req.params.action, takenAt: "2026-12-12T10:00:00Z", stale: false, data, refreshing: false, offline: false }),
  } as Parameters<typeof installFakeApi>[0]);
}

const open = (data: ClusterStatus) => {
  install(data);
  renderWithProviders(<ClusterSection device={HOST} />);
};

describe("the Cluster section", () => {
  it("is a section of a cluster node only", () => {
    const section = HYPERV_SECTIONS.find((s) => s.id === "cluster")!;
    expect(section.when!({ cluster: { node: true, name: "CL1" } } as HvStatus)).toBe(true);
    expect(section.when!({ cluster: { node: false, name: "" } } as HvStatus)).toBe(false);
    expect(section.when!(null)).toBe(false);
  });

  it("shows the nodes with their computers, the roles and the volumes, and says unknown where it is unknown", async () => {
    open(CLUSTER);
    expect(await screen.findByRole("link", { name: "NODE2" })).toHaveAttribute("href", "/devices/d2");
    expect(screen.getByText("This computer")).toBeInTheDocument();
    expect(await screen.findByText("No EasyRMM agent")).toBeInTheDocument();
    // only this node's own machine opens from here
    expect(screen.getByRole("button", { name: "web" })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "db" })).not.toBeInTheDocument();
    expect(screen.getAllByText("Unknown")).toHaveLength(2);
    expect(screen.getByText(/Whether a Cluster-Aware Updating run is in progress is not known/)).toBeInTheDocument();
  });

  it("warns of a run in progress", async () => {
    open({ ...CLUSTER, cauRunning: true });
    expect(await screen.findByText(/run is in progress on this cluster/)).toBeInTheDocument();
  });

  it.each([
    ["not_clustered", /not in a failover cluster/],
    ["service_stopped", /Cluster service of this node is not running/],
    ["tools_missing", /no failover cluster PowerShell module/],
  ] as const)("says %s in words", async (state, text) => {
    open({ ...CLUSTER, state, nodes: [], roles: [], volumes: [] });
    expect(await screen.findByText(text)).toBeInTheDocument();
  });
});
