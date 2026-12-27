import { describe, expect, it } from "vitest";
import type { Permission } from "../../../../../api/types";
import { HYPERV_REFUSALS } from "../refusals";
import { opActions, type HvOperation } from "../tasks/operations";
import type { VmRow } from "../types";
import { VM_ACTIONS, vmActions } from "../vmRegistry";
import { isWaitingReceive, moveCancellable, moveOutcome, moveText, networksParam, outcomeText, pairLabel, sizeMb, switchPlan, type MoveChecked } from "./move";

// The move to another host (ADR-0115 W3-3): when Cancel is offered, what the wizard and Tasks say from both records, and the receive's
// networks. The figures come from the lab's runs (HV1 and HV2, contoso.test).

const VM = "977673e1-aa31-41d5-9d1d-d28f14890fff";
const JOB = "BB0174C8-D19A-4867-86A8-5C7F085ED822";
const row = (extra: Partial<VmRow> = {}): VmRow => ({
  id: VM, name: "w3m-c1", state: "running", generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 2 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false, biosSerial: "", macs: [], ...extra,
});

const op = (extra: Partial<HvOperation> = {}): HvOperation => ({
  id: "a1", deviceId: "d1", deviceName: "HV-A", peerDeviceIds: ["d2"], kind: "migrate_send", action: "hyperv.vm_migrate", vmId: VM, vmName: "w3m-c1", hostName: "HV-A",
  steps: [], safeState: null, percent: 10, state: "running", open: true, epoch: 1, hold: true, holdStartedAt: "2026-12-26T23:10:00Z", lastProgressAt: "2026-12-26T23:10:00Z", holdReleasedBy: null,
  createdByLabel: "pat@example.com", createdAt: "2026-12-26T23:10:00Z", winmodJobIds: [], settledAt: null, adopted: false, closePending: false,
  detail: { pairOpId: "b1", role: "send", bind: { vmId: VM, vmName: "w3m-c1", path: "C:\\VMs" } }, ...extra,
});

const moving = (enabledState: number | null, present = true) =>
  op({ steps: [{ index: 0, name: "move", title: "Move", state: "running", percent: 40, jobId: JOB, startState: 2, vmNow: { present, enabledState, at: "2026-12-26T23:11:00Z" } } as never] });

const recv = (extra: Partial<HvOperation> = {}) =>
  op({
    id: "b1", deviceId: "d2", deviceName: "HV-B", peerDeviceIds: ["d1"], kind: "migrate_receive", action: "hyperv.vm_migrate_receive", hostName: "HV-B",
    steps: [
      { index: 0, name: "folder", title: "Folder", state: "done", percent: 100, jobId: null },
      { index: 1, name: "await", title: "Wait", state: "running", percent: 0, jobId: null },
    ],
    detail: { pairOpId: "a1", role: "receive", bind: { path: "C:\\VMs" } },
    ...extra,
  });

const CHECKED: MoveChecked = {
  vmId: VM, vmName: "w3m-c1", state: "running", generation: 2, sizeBytes: 2421161984, memoryBytes: 2147483648, disks: [{ path: "C:\\VMs\\w3m-c1\\d.vhdx", sizeBytes: 4194304 }],
  adapters: [
    { id: "e1467f30-d16a-43f4-b043-5933e488fe13", name: "Network Adapter", switchName: "Internal", connected: true },
    { id: "f2", name: "Spare", switchName: "", connected: false },
  ],
  checkpoints: 0, tpm: false, destination: "HV-B.contoso.test", folder: "C:\\VMs\\w3m-c1", host: { enabled: true, authentication: "kerberos", performance: "tcpip" },
  ports: { migration: true, smb: true }, hyperv: { ran: true, returnValue: 0, jobState: 7, errorCode: 0, seconds: 1, errors: [] }, problems: [], ready: true,
};

const ALL: Permission[] = ["hyperv.view", "hyperv.operate", "hyperv.manage", "hyperv.destroy"];
const can = (list: Permission[]) => (p: Permission) => list.includes(p);

describe("the Move entry", () => {
  it("is tier 3, for who may manage, and not for a clustered or half-made VM", () => {
    const keys = (vm: VmRow, list: Permission[]) => vmActions(vm, can(list) as never, VM_ACTIONS).map((a) => a.key);
    expect(VM_ACTIONS.find((a) => a.key === "move")!.tier).toBe(3);
    expect(keys(row(), ALL)).toContain("move");
    expect(keys(row({ state: "off" }), ALL)).toContain("move");
    expect(keys(row(), ["hyperv.view", "hyperv.operate"])).not.toContain("move");
    expect(keys(row({ clustered: true }), ALL)).not.toContain("move");
    expect(keys(row({ incomplete: true }), ALL)).not.toContain("move");
  });

  it("has a sentence for each refusal of the move", () => {
    for (const c of ["migration_disabled", "migration_auth", "migration_unreachable", "migration_smb_blocked", "migration_incompatible", "peer_not_trusted", "unencrypted_migration_refused", "vm_here"]) {
      expect(HYPERV_REFUSALS[c]).toBeTruthy();
    }
    // The network area's switch_missing is about this host's adapter; the move's names the destination.
    expect(moveText({ code: "switch_missing", message: "No switch Internal." })).toMatch(/^No switch Internal\. Create a virtual switch of the same name on the destination/);
    expect(moveText({ code: "migration_disabled", message: "x" })).toBe(HYPERV_REFUSALS.migration_disabled);
  });
});

describe("Cancel", () => {
  it("is offered while the source shows the VM in the state it started in, and not from the handover on", () => {
    expect(moveCancellable(moving(2))).toBe(true);
    // The handover: a running VM goes from 2 to 4, then leaves the source.
    expect(moveCancellable(moving(4))).toBe(false);
    expect(moveCancellable(moving(null, false))).toBe(false);
    // No reading of the VM yet, or no job: not offered.
    expect(moveCancellable(op({ steps: [{ index: 0, name: "move", title: "Move", state: "running", percent: 1, jobId: JOB }] }))).toBe(false);
    expect(moveCancellable(op({ steps: [{ index: 0, name: "move", title: "Move", state: "running", percent: 1, jobId: null, startState: 2, vmNow: { present: true, enabledState: 2, at: "" } } as never] }))).toBe(false);
    expect(moveCancellable(undefined)).toBe(false);
  });

  it("is the only Cancel Tasks offers on a send, and only before the handover", () => {
    const keys = (o: HvOperation) => opActions(o, can(ALL)).map((a) => a.key);
    expect(keys({ ...moving(2), winmodJobIds: [JOB] })).toContain("cancel");
    expect(opActions({ ...moving(2), winmodJobIds: [JOB] }, can(ALL)).find((a) => a.key === "cancel")!.label).toBe("Cancel the move");
    expect(keys({ ...moving(4), winmodJobIds: [JOB] })).not.toContain("cancel");
  });
});

describe("a waiting receive in Tasks", () => {
  it("offers Move now and Cancel the move to who may manage", () => {
    expect(isWaitingReceive(recv())).toBe(true);
    const keys = (o: HvOperation, list = ALL) => opActions(o, can(list)).map((a) => a.key);
    expect(keys(recv())).toEqual(expect.arrayContaining(["move_now", "cancel_move"]));
    expect(keys(recv(), ["hyperv.view", "hyperv.operate"])).not.toContain("move_now");
    // Once the move is under way, or the pair is ending, it does not.
    expect(isWaitingReceive(recv({ detail: { pairOpId: "a1", role: "receive", pairEnding: "2026-12-26T23:00:00Z" } }))).toBe(false);
    expect(isWaitingReceive(recv({ state: "succeeded", open: false }))).toBe(false);
    expect(isWaitingReceive(moving(2))).toBe(false);
  });

  it("names its pair", () => {
    expect(pairLabel(recv(), "HV-A")).toBe("Paired with HV-A: receive w3m-c1");
    expect(pairLabel(op(), undefined)).toBe("Paired with another host: send w3m-c1");
    expect(pairLabel(op({ detail: null }), "HV-B")).toBeNull();
  });
});

describe("where the move stands", () => {
  it("follows both records, then the server's verdict", () => {
    expect(moveOutcome(undefined, recv({ steps: [{ index: 0, name: "folder", title: "", state: "running", percent: 0, jobId: null }] }))).toBe("preparing");
    expect(moveOutcome(undefined, recv())).toBe("waiting");
    expect(moveOutcome(moving(2), recv())).toBe("moving");
    expect(moveOutcome(moving(4), recv())).toBe("handing_over");
    expect(moveOutcome(op({ state: "succeeded", open: false }), recv())).toBe("judging");
    expect(moveOutcome(op({ state: "not_started", open: false }), recv())).toBe("not_moved");
    expect(moveOutcome(op({ state: "succeeded", open: false, detail: { role: "send", moveVerdict: "moved" } }), recv())).toBe("moved");
    expect(moveOutcome(op({ state: "canceled", open: false }), recv({ open: false, state: "failed", detail: { role: "receive", moveVerdict: "not_moved" } }))).toBe("not_moved");
    expect(moveOutcome(op({ open: false, state: "failed", detail: { role: "send", moveVerdict: "unresolved" } }), undefined)).toBe("unresolved");
  });

  it("says it in plain words", () => {
    expect(outcomeText("moving", "w3m-c1", "HV-A", "HV-B")).toMatch(/stays on HV-A until the last moment/);
    expect(outcomeText("handing_over", "w3m-c1", "HV-A", "HV-B")).toMatch(/cannot be canceled now/);
    expect(outcomeText("not_moved", "w3m-c1", "HV-A", "HV-B")).toMatch(/it is on HV-A/);
    expect(outcomeText("unresolved", "w3m-c1", "HV-A", "HV-B")).toMatch(/Nothing is deleted/);
  });
});

describe("the receive's parameters", () => {
  it("pairs each connected adapter with the destination's switch of the same name, by ID", () => {
    const plan = switchPlan(CHECKED, [{ id: "c065e337-0421-4cb1-bccb-509419d2a771", name: "Internal" }]);
    expect(plan).toEqual([{ adapterId: "e1467f30-d16a-43f4-b043-5933e488fe13", adapter: "Network Adapter", switchName: "Internal", destId: "c065e337-0421-4cb1-bccb-509419d2a771" }]);
    expect(networksParam(plan)).toBe("e1467f30-d16a-43f4-b043-5933e488fe13=c065e337-0421-4cb1-bccb-509419d2a771");
    expect(switchPlan(CHECKED, [{ id: "x", name: "Other" }])[0]!.destId).toBeNull();
    expect(networksParam(switchPlan(CHECKED, []))).toBe("");
  });

  it("reserves the check's size in whole MiB", () => {
    expect(sizeMb(CHECKED)).toBe(2309);
    expect(sizeMb({ ...CHECKED, sizeBytes: 2421161985 })).toBe(2310);
    expect(sizeMb({ ...CHECKED, sizeBytes: 0 })).toBe(1);
  });
});
