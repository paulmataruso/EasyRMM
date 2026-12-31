import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { Permission } from "../../../../../api/types";
import { HYPERV_REFUSALS } from "../refusals";
import { HyperVHoldBadge } from "./HoldBadge";
import { Tasks } from "./Tasks";
import { RecoverDialog } from "./RecoverDialog";
import { OperationDialog } from "./OperationDialogs";
import { opActions, type HvOperation } from "./operations";

// The operations of a host in Tasks (ADR-0099 section 14): the list, the actions of each row by state and permission, and
// the dialogs with their typed names.

const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });
const OP = "3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22";
const JOB = "Microsoft:6D2A7B0C-0E1A-4E3F-8A2B-1C9D4E5F6A70";

const op = (extra: Partial<HvOperation> = {}): HvOperation => ({
  id: OP, deviceId: "d1", deviceName: "EASYRMM-HV", peerDeviceIds: [], kind: "apply", action: "hyperv.checkpoint_apply", vmId: "v1", vmName: "sql-prod-01",
  hostName: "EASYRMM-HV", steps: [{ index: 0, name: "checkpoint", title: "Make a checkpoint", state: "done", percent: 100, jobId: null }],
  safeState: { code: "apply.after.turn_off", text: "The VM is off. Resume applies the checkpoint." }, percent: 66, state: "interrupted", open: true, epoch: 3,
  hold: true, holdStartedAt: "2026-12-05T10:00:00Z", lastProgressAt: "2026-12-05T10:05:00Z", holdReleasedBy: null, createdByLabel: "pat@example.com",
  createdAt: "2026-12-05T10:00:00Z", winmodJobIds: [], settledAt: null, adopted: false, closePending: false, ...extra,
});

const ALL: Permission[] = ["hyperv.view", "hyperv.operate", "hyperv.manage", "hyperv.destroy"];
const can = (list: Permission[]) => (p: Permission) => list.includes(p);
const keys = (o: HvOperation, list: Permission[] = ALL) => opActions(o, can(list)).map((a) => a.key);

describe("the actions of an operation", () => {
  it("offers Resume, Roll back and Close for an interrupted one, by permission", () => {
    expect(keys(op())).toEqual(["resume", "rollback", "close", "release", "leftovers"]);
    // The permission of each is the one the server checks (ops.go): Resume and Release need manage; Roll back and Close need destroy.
    expect(keys(op(), ["hyperv.view", "hyperv.operate"])).toEqual(["leftovers"]);
    expect(keys(op(), ["hyperv.view", "hyperv.operate", "hyperv.manage"])).toEqual(["resume", "release", "leftovers"]);
    expect(keys(op(), ["hyperv.view"])).toEqual(["leftovers"]);
    expect(keys(op({ state: "running", winmodJobIds: [JOB] }), ["hyperv.view", "hyperv.operate"])).toEqual(["leftovers"]);
    expect(keys(op({ state: "running", winmodJobIds: [JOB] }), ["hyperv.view", "hyperv.manage"])).toEqual(["cancel", "release", "leftovers"]);
  });

  it("offers Cancel only for a running one that names a job, and never Resume", () => {
    expect(keys(op({ state: "running", winmodJobIds: [JOB] }))).toEqual(["cancel", "close", "release", "leftovers"]);
    expect(keys(op({ state: "running", winmodJobIds: [] }))).toEqual(["close", "release", "leftovers"]);
  });

  it("offers nothing to change for an ended one", () => {
    expect(keys(op({ state: "succeeded", open: false, hold: false }))).toEqual(["leftovers"]);
    expect(keys(op({ state: "abandoned", open: false, hold: false }))).toEqual(["leftovers"]);
  });

  it("has a sentence for each refusal the server or the host gives", () => {
    for (const code of ["operation_exists", "stale_request", "host_offline", "restart_pending", "not_interrupted", "not_closable", "peer_inventory_stale", "easypatch_agent_too_old"]) {
      expect(HYPERV_REFUSALS[code]).toBeTruthy();
    }
  });
});

const stranded = (extra: Partial<HvOperation> = {}) =>
  op({
    kind: "replica_reverse", action: "hyperv.replica_reverse", deviceId: "d2", deviceName: "EASYRMM-HV2", hostName: "EASYRMM-HV2", peerDeviceIds: ["d1"], vmName: "web-1",
    steps: [
      { index: 0, name: "fail_over", title: "Fail over", state: "done", percent: 100, jobId: null },
      { index: 1, name: "reverse", title: "Reverse", state: "failed", percent: 0, jobId: null },
      { index: 2, name: "start", title: "Start", state: "pending", percent: 0, jobId: null },
    ],
    ...extra,
  });

describe("Recover", () => {
  it("is offered only for a switch-over that stopped between the failover and the reversal, to who may destroy", () => {
    expect(keys(stranded())).toContain("recover");
    expect(keys(stranded(), ["hyperv.view", "hyperv.manage"])).not.toContain("recover");
    expect(keys(stranded({ state: "running" }))).not.toContain("recover");
    const steps = (fail: string, reverse: string) => [
      { index: 0, name: "fail_over", title: "", state: fail, percent: 0, jobId: null },
      { index: 1, name: "reverse", title: "", state: reverse, percent: 0, jobId: null },
    ];
    // A plain reversal skips the failover; one not begun has nothing to recover; a finished reversal cannot be rolled back.
    expect(keys(stranded({ steps: steps("skipped", "failed") }))).not.toContain("recover");
    expect(keys(stranded({ steps: steps("pending", "pending") }))).not.toContain("recover");
    expect(keys(stranded({ steps: steps("done", "done") }))).not.toContain("recover");
    expect(keys(stranded({ peerDeviceIds: [] }))).not.toContain("recover");
    expect(keys(op())).not.toContain("recover");
  });

  function recoverWorld(rolledBack: Partial<HvOperation>, refuseCancel = false) {
    const runs: FakeRequest[] = [];
    let record = stranded();
    installFakeApi({
      ...baseRoutes(SESSION),
      "GET /devices/d1/hyperv/operations": () => ok({ items: [record] }),
      "POST /devices/:id/winmod-read/:action": () => ok({ action: "hyperv.op_status", takenAt: "2026-12-05T10:00:00Z", stale: false, refreshing: false, offline: false, data: {} }),
      "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
        runs.push(req);
        if (req.params.action === "hyperv.op_rollback") record = stranded(rolledBack);
        return ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-12-05T11:00:00Z" });
      },
      "GET /winmod/runs/:id": (req: FakeRequest) =>
        ok(req.params.id === "hyperv.replica_failover_planned" && refuseCancel
          ? { runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: false, failure: { code: "replica_state", message: "no" } }
          : { runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: true, data: {} }),
    } as Parameters<typeof installFakeApi>[0]);
    return runs;
  }

  async function recover() {
    renderWithProviders(<RecoverDialog device={HOST} op={stranded()} onClose={() => {}} pollMs={1} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "web-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Recover" }));
    return dialog;
  }

  it("rolls back on the replica host, waits for the record, and then cancels on the primary", async () => {
    const runs = recoverWorld({ state: "rolled_back", open: false, epoch: 4 });
    await recover();
    await waitFor(() => expect(runs).toHaveLength(2));
    expect(runs[0]!.params).toEqual({ id: "d2", action: "hyperv.op_rollback" });
    expect(runs[0]!.body).toEqual({ params: { opId: OP, epoch: 3, vmName: "web-1" }, confirm: "hyperv.op_rollback:web-1" });
    expect(runs[1]!.params).toEqual({ id: "d1", action: "hyperv.replica_failover_planned" });
    expect(runs[1]!.body).toEqual({
      params: { opId: expect.any(String), vmId: "v1", vmName: "web-1", peerDeviceId: "d2", mode: "cancel", startAfter: true },
      confirm: "hyperv.replica_failover_planned:web-1",
    });
  });

  it("cancels nothing when the roll back does not finish", async () => {
    const runs = recoverWorld({ state: "interrupted", epoch: 4, safeState: { code: "x", text: "The replica is still changing." } });
    const dialog = await recover();
    expect(await within(dialog).findByText(/did not finish, so nothing was canceled/)).toBeInTheDocument();
    expect(runs).toHaveLength(1);
  });

  it("offers the cancel again, without a second roll back, when the primary refuses it", async () => {
    const runs = recoverWorld({ state: "rolled_back", open: false, epoch: 4 }, true);
    const dialog = await recover();
    await userEvent.click(await within(dialog).findByRole("button", { name: "Try the cancel again" }));
    await waitFor(() => expect(runs).toHaveLength(3));
    expect(runs.map((r) => r.params.action)).toEqual(["hyperv.op_rollback", "hyperv.replica_failover_planned", "hyperv.replica_failover_planned"]);
  });
});

const SESSION = sessionView({ isSuperAdmin: false, permissions: ALL });

function install(records: HvOperation[]) {
  const runs: FakeRequest[] = [];
  const closed: FakeRequest[] = [];
  const api = installFakeApi({
    ...baseRoutes(SESSION),
    "GET /devices/d1/hyperv/operations": () => ok({ items: records }),
    "GET /hyperv/hosts/d1/sessions": () => ok({ items: [] }),
    "POST /devices/:id/winmod-read/:action": () =>
      ok({
        action: "hyperv.tasks", takenAt: "2026-12-05T10:00:00Z", stale: false, refreshing: false, offline: false,
        data: { items: [{ id: JOB, type: "Export", typeCode: 1, vmId: "v1", vmName: "sql-prod-01", percent: 40, state: "running", started: null, errorCode: 0, message: "" },
          { id: "Microsoft:OTHER", type: "Merge", typeCode: 2, vmId: "v2", vmName: "web", percent: 10, state: "running", started: null, errorCode: 0, message: "" }] },
      }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs.push(req);
      return ok({ jobId: "j", runId: "r1", action: req.params.action, status: "queued", expiresAt: "2026-12-05T11:00:00Z" });
    },
    "GET /winmod/runs/r1": () => ok({ runId: "r1", deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: true, data: { opId: OP, epoch: 4 } }),
    "POST /hyperv/operations/:id/close-offline": (req: FakeRequest) => {
      closed.push(req);
      return ok({});
    },
  });
  return { api, runs, closed };
}

describe("Tasks", () => {
  it("lists the operations first and leaves out the jobs a record names", async () => {
    install([op({ winmodJobIds: [JOB] })]);
    renderWithProviders(<Tasks device={HOST} />);
    expect(await screen.findByText("Operations")).toBeInTheDocument();
    expect(screen.getByText("Other Hyper-V jobs")).toBeInTheDocument();
    expect(screen.getByText("The VM is off. Resume applies the checkpoint.")).toBeInTheDocument();
    expect(screen.getByText(/Restarts and shutdowns of this host wait/)).toBeInTheDocument();
    // The export that the record names is not listed again; the merge no record names is.
    expect(screen.queryByText("Export")).not.toBeInTheDocument();
    expect(screen.getByText("Merge")).toBeInTheDocument();
  });

  it("opens the row's menu on a right click, and resumes with the VM's name typed and the record's epoch", async () => {
    const { runs } = install([op()]);
    renderWithProviders(<Tasks device={HOST} />);
    const cell = await screen.findByText("checkpoint apply");
    const row = cell.closest("tr")!;
    await userEvent.pointer({ keys: "[MouseRight]", target: row });
    await userEvent.click(await screen.findByRole("menuitem", { name: "Resume" }));
    const dialog = await screen.findByRole("dialog");
    const confirm = within(dialog).getByRole("button", { name: "Resume" });
    expect(confirm).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox"), "sql-prod-01");
    await userEvent.click(confirm);
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.params.action).toBe("hyperv.op_resume");
    expect(runs[0]!.body).toEqual({ params: { opId: OP, epoch: 3, vmName: "sql-prod-01" }, confirm: "hyperv.op_resume:sql-prod-01" });
  });

  it("closes with the typed name, and by the server alone when the host is away", async () => {
    const { runs, closed } = install([op()]);
    renderWithProviders(<Tasks device={HOST} />);
    const row = (await screen.findByText("checkpoint apply")).closest("tr")!;
    await userEvent.click(within(row).getByRole("button", { name: "Actions for sql-prod-01" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Close" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "sql-prod-01");
    await userEvent.click(within(dialog).getByRole("button", { name: "Close it" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.params.action).toBe("hyperv.op_close");
    expect(runs[0]!.body).toEqual({ params: { opId: OP, epoch: 3, vmName: "sql-prod-01" }, confirm: "hyperv.op_close:sql-prod-01" });
    expect(closed).toHaveLength(0);
  });

  it("sends the action of a record listed through its peer to the host that keeps it", async () => {
    const { runs } = install([op({ deviceId: "d2", deviceName: "EASYRMM-HV2", hostName: "EASYRMM-HV2", peerDeviceIds: ["d1"] })]);
    renderWithProviders(<Tasks device={HOST} />);
    const row = (await screen.findByText("checkpoint apply")).closest("tr")!;
    await userEvent.click(within(row).getByRole("button", { name: "Actions for sql-prod-01" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Resume" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText("This operation is kept by EASYRMM-HV2, so the action is sent there.")).toBeInTheDocument();
    await userEvent.type(within(dialog).getByRole("textbox"), "sql-prod-01");
    await userEvent.click(within(dialog).getByRole("button", { name: "Resume" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.params.id).toBe("d2");
    expect(runs[0]!.params.action).toBe("hyperv.op_resume");
  });
});

describe("the hold badge", () => {
  const roles = { known: true, reportedAt: null, roles: [{ module: "hyperv", name: "hyperv", label: "Hyper-V", state: "present", enabled: true }] } as never;

  it("shows while an open operation holds the computer, and links to it", async () => {
    install([op()]);
    renderWithProviders(<HyperVHoldBadge device={HOST} roles={roles} />);
    expect(await screen.findByText("Restarts held")).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "See the operation" })).toBeInTheDocument();
  });

  it("is not shown once the hold is released or the operation ended", async () => {
    install([op({ hold: false }), op({ id: "x", state: "succeeded", open: false })]);
    renderWithProviders(<HyperVHoldBadge device={HOST} roles={roles} />);
    await waitFor(() => expect(screen.queryByText("Restarts held")).not.toBeInTheDocument());
  });

  it("is not shown on a computer without the role", async () => {
    install([op()]);
    renderWithProviders(<HyperVHoldBadge device={HOST} roles={{ known: true, reportedAt: null, roles: [] }} />);
    expect(screen.queryByText("Restarts held")).not.toBeInTheDocument();
  });
});

describe("Leftovers", () => {
  const row = (extra: Record<string, unknown>) => ({ opId: "aaaaaaaa-1", outputIndex: 0, kind: "folder", path: "C:\\mv\\web", sizeBytes: 0, reason: "A folder of an operation.", deletable: true, refusal: null, ...extra });

  it("lists a path once, says how many operations left it, deletes it for all of them, and says why an export is kept", async () => {
    const runs: FakeRequest[] = [];
    const items = [
      row({ also: [{ opId: "bbbbbbbb-2", outputIndex: 1 }] }),
      row({ opId: "cccccccc-3", kind: "export", path: "\\\\srv\\exports\\web", reason: "The export of web made on 2026-12-30. Delete it when you no longer need it.", deletable: false, refusal: "export_on_share" }),
    ];
    installFakeApi({
      ...baseRoutes(SESSION),
      "POST /devices/:id/winmod-read/:action": () => ok({ action: "hyperv.leftovers_list", takenAt: "2026-12-05T10:00:00Z", stale: false, refreshing: false, offline: false, data: { leftovers: items, truncated: false } }),
      "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
        runs.push(req);
        return ok({ jobId: "j", runId: "r1", action: req.params.action, status: "queued", expiresAt: "2026-12-05T11:00:00Z" });
      },
      "GET /winmod/runs/r1": () => ok({ runId: "r1", deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: true, data: { deleted: [{ opId: "aaaaaaaa-1", outputIndex: 0 }], kept: [] } }),
    } as Parameters<typeof installFakeApi>[0]);
    renderWithProviders(<OperationDialog device={HOST} op={op()} which="leftovers" offline={false} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    expect(await within(dialog).findByText("Left by 2 operations: aaaaaaaa, bbbbbbbb.")).toBeInTheDocument();
    expect(within(dialog).getByText(/The export of web made on 2026-12-30.*another computer uses a file/)).toBeInTheDocument();
    const [first, share] = within(dialog).getAllByRole("checkbox");
    expect(share).toBeDisabled();
    await userEvent.click(first!);
    await userEvent.click(within(dialog).getByRole("button", { name: /Delete 1/ }));
    const confirm = await screen.findByRole("dialog");
    await userEvent.type(within(confirm).getByRole("textbox"), HOST.name);
    await userEvent.click(within(confirm).getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect((runs[0]!.body as { params: { items: string } }).params.items).toBe("aaaaaaaa-1:0,bbbbbbbb-2:1");
  });
});
