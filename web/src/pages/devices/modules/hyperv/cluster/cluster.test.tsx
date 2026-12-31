import { describe, expect, it } from "vitest";
import { moveText } from "../migrate/move";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import type { Device } from "../../../../../api/types";
import { renderWithProviders } from "../../../../../test/render";
import { HYPERV_SECTIONS } from "../sections";
import { clusterOutcomeText, isWaitingReceive, moveCancellable, moveOutcome } from "../migrate/move";
import { opActions, type HvOperation } from "../tasks/operations";
import type { HvStatus, VmRow } from "../types";
import { ClusterSection } from "./ClusterSection";
import { StopClusteredVmDialog } from "./StopRoleDialog";
import type { ClusterStatus } from "./types";
import { vmActions } from "../vmRegistry";

const HOST = device("d1", "NODE1", { platform: "windows" });
const SESSION = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view"] });

const CLUSTER: ClusterStatus = {
  state: "ok",
  localNode: "NODE1",
  name: "CL1",
  id: "c1",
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

const role = (extra: Partial<HvOperation> = {}, step: Record<string, unknown> = {}): HvOperation =>
  ({
    id: "a1", kind: "cluster_move", state: "running", open: true, winmodJobIds: ["g1"], detail: { pairOpId: "b1", role: "send" },
    steps: [{ index: 0, name: "move", state: "running", percent: 40, jobId: "g1", moveType: "live", startState: 2, vmNow: { present: true, enabledState: 2, at: "" }, ...step }],
    ...extra,
  }) as unknown as HvOperation;

describe("a role's move in Tasks and the wizard", () => {
  it("offers Cancel for a live migration before the handover only, and never for a quick one", () => {
    expect(moveCancellable(role())).toBe(true);
    expect(moveCancellable(role({}, { vmNow: { present: true, enabledState: 4, at: "" } }))).toBe(false);
    expect(moveCancellable(role({}, { moveType: "quick" }))).toBe(false);
    expect(opActions(role(), () => true).map((a) => a.label)).toContain("Cancel the move");
    expect(opActions(role({}, { moveType: "quick" }), () => true).map((a) => a.key)).not.toContain("cancel");
    expect(moveOutcome(role({}, { moveType: "quick" }), undefined)).toBe("moving");
    expect(moveOutcome(role({}, { vmNow: { present: false, enabledState: null, at: "" } }), undefined)).toBe("handing_over");
  });

  it("offers Move now on a node that waits, and says where a role ended", () => {
    const waiting = role({ kind: "cluster_receive", detail: { pairOpId: "a1", role: "receive" } }, { name: "await" });
    expect(isWaitingReceive(waiting)).toBe(true);
    expect(clusterOutcomeText("moved", "web", "NODE1", "NODE2", true)).toMatch(/start it if it is offline/);
    expect(clusterOutcomeText("moved", "web", "NODE1", "NODE2", false)).toBe("web is on NODE2 now.");
    expect(clusterOutcomeText("not_moved", "web", "NODE1", "NODE2", true)).toMatch(/it is on NODE1/);
  });
});

describe("what a role offers", () => {
  const MANAGE = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view", "hyperv.operate", "hyperv.manage"] });
  const HEALTHY: ClusterStatus = { ...CLUSTER, nodes: [{ name: "NODE1", state: "up" }, { name: "NODE2", state: "up" }, { name: "NODE3", state: "up" }], cauRunning: false };
  const peer = { ...device("d2", "NODE2", { platform: "windows", hostname: "NODE2", agent: {} as Device["agent"] }), online: true };
  const host = { ...HOST, online: true };

  function installWith(data: ClusterStatus, refuse?: { code: string; message: string }) {
    const runs: { action: string; device: string; params: Record<string, unknown> }[] = [];
    installFakeApi({
      ...baseRoutes(MANAGE),
      "GET /devices": () => ok({ items: [host, peer], next: null }),
      "GET /devices/:id/hyperv/operations": () => ok({ items: [] }),
      "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
        ok({ action: req.params.action, takenAt: "2026-12-12T10:00:00Z", stale: false, data: req.params.action === "hyperv.vm_get" ? { disks: [{ vhd: { fileSizeBytes: 2 ** 20 } }], memoryAssigned: 0 } : data, refreshing: false, offline: false }),
      "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
        runs.push({ action: req.params.action!, device: req.params.id!, params: (req.body as { params: Record<string, unknown> }).params });
        return ok({ runId: "r1" });
      },
      "GET /winmod/runs/:run": () =>
        refuse
          ? ok({ status: "succeeded", ok: false, failure: refuse, finishedAt: "2026-12-12T10:00:00Z" })
          : ok({ status: "succeeded", ok: true, data: {}, finishedAt: "2026-12-12T10:00:00Z" }),
    } as Parameters<typeof installFakeApi>[0]);
    return runs;
  }

  it("starts an offline or failed role with one click", async () => {
    const runs = installWith(HEALTHY);
    renderWithProviders(<ClusterSection device={host} />);
    await userEvent.click(await screen.findByRole("button", { name: "Start" }));
    await waitFor(() => expect(runs).toEqual([{ action: "hyperv.cluster_role_start", device: "d1", params: { groupId: "g2", vmId: "vm-2" } }]));
  });

  it("shows the reason the cluster logged when a role does not start", async () => {
    const why = "The virtual machine did not start: the role is failed on NODE2. Not enough memory.";
    installWith(HEALTHY, { code: "role_start_failed", message: why });
    renderWithProviders(<ClusterSection device={host} />);
    await userEvent.click(await screen.findByRole("button", { name: "Start" }));
    expect(await screen.findByText(why)).toBeInTheDocument();
  });

  it("keeps the node's words where they name the adapter and switch", () => {
    const message = 'The adapter "Network Adapter" is a protected network, and the switch "LAN" is not an external switch on the other node.';
    expect(moveText({ code: "protected_network", message })).toBe(message);
    expect(moveText({ code: "role_stopped", message: "x" })).toMatch(/stopped as a whole/);
  });

  it("moves a role only to a node with an agent, after the name is typed, the other node first", async () => {
    const runs = installWith(HEALTHY);
    renderWithProviders(<ClusterSection device={host} />);
    await userEvent.click(await screen.findByRole("button", { name: /Move to another node/ }));
    expect(await screen.findByRole("option", { name: "NODE3 (no EasyRMM agent)" })).toBeDisabled();
    await userEvent.selectOptions(screen.getByLabelText("Move to"), "NODE2");
    const move = screen.getByRole("button", { name: "Move" });
    expect(move).toBeDisabled();
    await userEvent.type(screen.getByLabelText("Name of the virtual machine"), "web");
    await waitFor(() => expect(move).toBeEnabled());
    await userEvent.click(move);
    await waitFor(() => expect(runs.length).toBeGreaterThan(0));
    expect(runs[0]).toMatchObject({ action: "hyperv.cluster_vm_receive", device: "d2", params: { groupId: "g1", vmId: "vm-1", vmName: "web", type: "live", peerDeviceId: "d1" } });
  });

  it("says a role stopped as a whole cannot be moved, and starts no move", async () => {
    const runs = installWith({ ...HEALTHY, roles: [{ ...HEALTHY.roles[0]!, state: "offline", stopped: true }] });
    renderWithProviders(<ClusterSection device={host} />);
    await userEvent.click(await screen.findByRole("button", { name: /Move to another node/ }));
    expect(screen.getByText(/stopped as a whole/)).toBeInTheDocument();
    await userEvent.selectOptions(await screen.findByLabelText("Move to"), "NODE2");
    await userEvent.type(screen.getByLabelText("Name of the virtual machine"), "web");
    expect(screen.getByRole("button", { name: "Move" })).toBeDisabled();
    expect(runs).toEqual([]);
  });

  it.each([
    ["Shut down", "hyperv.cluster_role_stop", { how: "shutdown" }],
    ["Save state", "hyperv.cluster_role_stop", { how: "save" }],
    ["Turn off", "hyperv.cluster_role_turn_off", {}],
  ] as const)("stops a running role: %s, after the name is typed, and says the cluster will not start it again", async (choice, action, extra) => {
    const runs = installWith(HEALTHY);
    renderWithProviders(<ClusterSection device={host} />);
    await userEvent.click(await screen.findByRole("button", { name: "Stop…" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/will not start this virtual machine again/)).toBeInTheDocument();
    await userEvent.click(within(dialog).getByRole("radio", { name: choice }));
    const stop = within(dialog).getByRole("button", { name: "Stop" });
    expect(stop).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText("Name of the virtual machine"), "web");
    await userEvent.click(stop);
    await waitFor(() => expect(runs).toEqual([{ action, device: "d1", params: { groupId: "g1", vmId: "vm-1", vmName: "web", ...extra } }]));
  });

  it("offers Stop role in the menu of a running clustered machine only, and finds its role in the cluster", async () => {
    const vm = { id: "vm-1", name: "web", state: "paused", clustered: true, incomplete: false } as VmRow;
    const offered = (v: VmRow) => vmActions(v, () => true).map((a) => a.key);
    expect(offered(vm)).toContain("cluster_stop");
    expect(offered({ ...vm, state: "off" })).not.toContain("cluster_stop");
    expect(offered({ ...vm, clustered: false })).not.toContain("cluster_stop");
    installWith(HEALTHY);
    renderWithProviders(<StopClusteredVmDialog device={host} vm={vm} onClose={() => undefined} />);
    // a paused machine cannot be asked to shut down
    expect(await screen.findByRole("radio", { name: "Save state" })).toBeInTheDocument();
    expect(screen.queryByRole("radio", { name: "Shut down" })).not.toBeInTheDocument();
  });

  it("moves the storage to a folder of a volume that is online", async () => {
    const runs = installWith({ ...HEALTHY, volumes: [{ ...CLUSTER.volumes[0]!, state: "online" }] });
    renderWithProviders(<ClusterSection device={host} />);
    await userEvent.click(await screen.findByRole("button", { name: /Move storage/ }));
    await userEvent.selectOptions(screen.getByLabelText("Cluster shared volume"), "v1");
    await userEvent.type(screen.getByLabelText("Name of the virtual machine"), "web");
    await userEvent.click(screen.getByRole("button", { name: "Move" }));
    await waitFor(() => expect(runs.find((r) => r.action === "hyperv.cluster_vm_move_storage")?.params).toMatchObject({ groupId: "g1", path: "C:\\ClusterStorage\\Volume1\\web" }));
  });

  it("offers nothing to who may only look", async () => {
    open(HEALTHY);
    expect(await screen.findByRole("button", { name: "web" })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /Start|Stop|Move/ })).not.toBeInTheDocument();
  });
});
