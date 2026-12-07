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
    expect(keys(op(), ["hyperv.view", "hyperv.operate"])).toEqual(["resume", "leftovers"]);
    expect(keys(op(), ["hyperv.view"])).toEqual(["leftovers"]);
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
