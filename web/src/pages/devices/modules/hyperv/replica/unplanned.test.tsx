import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { alertEntry, device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { HYPERV_REFUSALS } from "../refusals";
import type { VmDetail } from "../types";
import { BUTTONS, ReplicationView } from "./ReplicationView";
import { SPLIT_BRAIN, SplitBrainBanner } from "./Unplanned";
import type { ReplicaStatus, ReplicaVmStatus } from "./types";

// The unplanned failover (ADR-0115 section 6.2, W3-7b) in the console: the typed SPLIT-BRAIN acknowledgement, the warnings said before the
// request is sent, completing and rolling back, removing the old copy, and the split-brain banner on both hosts.

const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const HOST = device("d1", "EASYRMM-HV2", { platform: "windows" });
// The primary is down: its agent was last in touch an hour before the test's clock.
const PEER = device("d2", "EASYRMM-HV", { platform: "windows", online: false, lastSeenAt: "2026-01-01T00:00:00Z" });
const SESSION = sessionView({ isSuperAdmin: false, permissions: ["hyperv.view", "hyperv.operate", "hyperv.manage", "hyperv.destroy", "alert.view"] });
const detail = (state = "running") => ({ id: G1, name: "web-1", clustered: false, state }) as unknown as VmDetail;

const vmStatus = (extra: Partial<ReplicaVmStatus>): ReplicaVmStatus => ({
  vmId: G1, name: "web-1", state: "replicating", mode: "replica", health: "normal", relationship: "simple", primaryServer: "easyrmm-hv.corp.example", replicaServer: "easyrmm-hv2.corp.example",
  replicaPort: 80, authentication: "kerberos", frequencySeconds: 300, compression: true, lastReplication: "2026-12-17T10:00:00Z", pendingBytes: 0, missedCycles: 0,
  allowed: [], protection: { protected: false, reasons: [] }, unencrypted: false, risks: [], ...extra,
});

function install(vm: Partial<ReplicaVmStatus>, extra: Record<string, unknown> = {}) {
  const runs: Record<string, FakeRequest> = {};
  const reply: ReplicaStatus = { scope: "vm", host: null, vm: vmStatus(vm) };
  installFakeApi({
    ...baseRoutes(SESSION),
    "GET /devices": ok({ items: [HOST, PEER] }),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) => ok({ action: req.params.action, takenAt: "2026-12-17T10:00:00Z", stale: false, data: reply, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs[req.params.action!] = req;
      return ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-12-17T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) =>
      ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-12-17T10:00:00Z", ok: true, data: { done: true } }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0]);
  return runs;
}

async function open(name: string) {
  await userEvent.click(await screen.findByRole("button", { name }));
  return screen.findByRole("dialog");
}

describe("the unplanned failover", () => {
  it("is a tier 3 action of hyperv.destroy, like completing and rolling back, and its refusals have sentences", () => {
    for (const a of ["failover_unplanned", "failover_complete", "failover_rollback"] as const) {
      expect(BUTTONS[a].permission).toBe("hyperv.destroy");
      expect(BUTTONS[a].danger).toBe(true);
    }
    for (const c of ["replica_peer_mismatch", "recovery_point_missing"]) expect(HYPERV_REFUSALS[c]).toBeTruthy();
  });

  it("says before anything is sent that a live primary is paused, and sends the SPLIT-BRAIN acknowledgement with the primary and a fresh operation ID", async () => {
    const runs = install({ allowed: ["failover_unplanned", "remove"] });
    renderWithProviders(<ReplicationView device={HOST} vm={detail("off")} />);
    const dialog = await open("Fail over, the primary is down...");
    expect(within(dialog).getByText(/Hyper-V pauses web-1 there/)).toBeInTheDocument();
    expect(within(dialog).getByText(/What the primary wrote after that point is lost/)).toBeInTheDocument();
    await within(dialog).findByRole("option", { name: PEER.name });
    expect(within(dialog).getByRole("combobox", { name: /primary host/i })).toHaveValue("d2");
    expect(within(dialog).queryByText(/in touch in the last ten minutes/)).toBeNull();
    const go = within(dialog).getByRole("button", { name: "Fail over" });
    // The VM's name alone is not the acknowledgement.
    const box = within(dialog).getByRole("textbox", { name: "Type SPLIT-BRAIN web-1 to confirm" });
    await userEvent.type(box, "web-1");
    expect(go).toBeDisabled();
    await userEvent.clear(box);
    await userEvent.type(box, "SPLIT-BRAIN web-1");
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.replica_failover_unplanned"]).toBeDefined());
    const body = runs["hyperv.replica_failover_unplanned"]!.body as { params: Record<string, unknown>; confirm?: string; acks?: string[] };
    expect(body.confirm).toBe("hyperv.replica_failover_unplanned:web-1");
    expect(body.acks).toEqual(["SPLIT-BRAIN web-1"]);
    expect(body.params).toMatchObject({ vmId: G1, vmName: "web-1", peerDeviceId: "d2", startVm: true });
    expect(body.params.recoveryPointId).toBeUndefined();
    expect(String(body.params.opId)).toMatch(/^[0-9a-f-]{36}$/);
  });

  it("warns that the server will refuse while the primary has been in touch in the last ten minutes", async () => {
    install({ allowed: ["failover_unplanned"] }, { "GET /devices": ok({ items: [HOST, { ...PEER, online: true, lastSeenAt: new Date().toISOString() }] }) });
    renderWithProviders(<ReplicationView device={HOST} vm={detail("off")} />);
    const dialog = await open("Fail over, the primary is down...");
    expect(await within(dialog).findByText(/in touch in the last ten minutes/)).toBeInTheDocument();
  });

  it("says that a roll back turns the VM off and discards what it wrote, and that completing cannot be undone", async () => {
    const runs = install({ state: "failed_over_waiting_completion", allowed: ["failover_complete", "failover_rollback", "reverse"] });
    renderWithProviders(<ReplicationView device={HOST} vm={detail()} />);
    let dialog = await open("Roll back the failover...");
    expect(within(dialog).getByText(/turns web-1 off on this host and discards everything it wrote here/)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByRole("textbox"), "web-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Roll back" }));
    await waitFor(() => expect(runs["hyperv.replica_failover_rollback"]).toBeDefined());
    expect(runs["hyperv.replica_failover_rollback"]!.body).toEqual({ params: { vmId: G1, vmName: "web-1" }, confirm: "hyperv.replica_failover_rollback:web-1" });
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    dialog = await open("Complete the failover...");
    expect(within(dialog).getByText(/cannot be undone/)).toBeInTheDocument();
    // After a failover, protecting the VM again starts with the old copy on the old primary.
    expect(screen.getByText("Protect it again")).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "EASYRMM-HV" })).toHaveAttribute("href", `/devices/d2?tab=hyperv&section=machines&vm=${G1}&view=replication`);
  });

  it("offers removing the old copy on the old primary once it is off, naming the host that holds the VM now", async () => {
    const runs = install({ mode: "primary", state: "error", health: "critical", allowed: ["remove", "resume"], primaryServer: "easyrmm-hv2.corp.example", replicaServer: "easyrmm-hv.corp.example" });
    const OLD = device("d1", "EASYRMM-HV2", { platform: "windows" });
    renderWithProviders(<ReplicationView device={OLD} vm={detail("off")} />);
    const dialog = await open("Remove the old copy...");
    expect(within(dialog).getByText(/Its disks are not deleted/)).toBeInTheDocument();
    await within(dialog).findByRole("option", { name: PEER.name });
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Type web-1 to confirm" }), "web-1");
    const go = within(dialog).getByRole("button", { name: "Remove the old copy" });
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.vm_remove_old_copy"]).toBeDefined());
    expect(runs["hyperv.vm_remove_old_copy"]!.body).toEqual({ params: { vmId: G1, vmName: "web-1", peerDeviceId: "d2" }, confirm: "hyperv.vm_remove_old_copy:web-1" });
  });

  it("does not offer removing a primary that runs, or one that is healthy", async () => {
    install({ mode: "primary", state: "error", allowed: ["remove"] });
    renderWithProviders(<ReplicationView device={HOST} vm={detail("running")} />);
    await screen.findByRole("group", { name: "Replication actions" });
    expect(screen.queryByRole("button", { name: "Remove the old copy..." })).toBeNull();
  });
});

describe("the split-brain banner", () => {
  const alert = alertEntry("a1", "Hyper-V split brain", { kind: SPLIT_BRAIN as never, subject: "op1", subjectLabel: "web-1", detail: "Two copies of web-1 are live." });
  const routes = (old: string) => ({
    "GET /alerts": ok({ items: [alert, alertEntry("a2", "CPU", { kind: "cpu" })], next: null }),
    "GET /hyperv/operations/:id": ok({ id: "op1", deviceId: old === "d1" ? "d2" : "d1", peerDeviceIds: [old], kind: "replica_failover_unplanned", vmId: G1, vmName: "web-1" }),
  });
  it("offers turning off the copy on the old primary", async () => {
    install({}, {
      ...routes("d1"),
      "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
        ok({ action: req.params.action, takenAt: "2026-12-17T10:00:00Z", stale: false, refreshing: false, offline: false,
          data: req.params.action === "hyperv.vm_get" ? { ...detail("running"), clustered: false, incomplete: false } : { scope: "vm", host: null, vm: vmStatus({ mode: "primary" }) } }),
    });
    renderWithProviders(<SplitBrainBanner device={HOST} />);
    expect(await screen.findByText("Two copies of web-1 are live")).toBeInTheDocument();
    await userEvent.click(await screen.findByRole("button", { name: "Turn off the copy here..." }));
    expect(await screen.findByRole("dialog")).toBeInTheDocument();
  });
  it("links to the old primary from the host that took the VM over", async () => {
    install({}, routes("d2"));
    renderWithProviders(<SplitBrainBanner device={HOST} />);
    expect(await screen.findByRole("link", { name: "Turn off the copy on the old primary" })).toHaveAttribute("href", `/devices/d2?tab=hyperv&section=machines&vm=${G1}&view=replication`);
    expect(screen.queryByText("CPU")).toBeNull();
  });
});
