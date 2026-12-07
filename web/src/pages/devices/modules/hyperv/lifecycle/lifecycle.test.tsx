import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { Permission } from "../../../../../api/types";
import type { VmRow } from "../types";
import { HYPERV_REFUSALS } from "../refusals";
import { VM_ACTIONS as ALL_ACTIONS, bulkActions as bulkOf, vmActions } from "../vmRegistry";
import { LIFECYCLE_ACTIONS } from "./actions";

// The lifecycle's menu by state, who may use it, and its dialogs (ADR-0099 sections 4 and 5.2).

const row = (id: string, name: string, extra: Partial<VmRow> = {}): VmRow => ({
  id, name, state: "off", generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false,
  biosSerial: "", macs: [], ...extra,
});
const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const G2 = "b1ff204a-031a-4097-8b66-7d5b4533771d";
const all = () => true;
// The registry holds the access lines too (access/access.test.tsx covers them); these tests are about the lifecycle's own.
const lifecycleKeys = new Set(LIFECYCLE_ACTIONS.map((a) => a.key));
const VM_ACTIONS = ALL_ACTIONS.filter((a) => lifecycleKeys.has(a.key));
const bulkActions = (vms: VmRow[], can: (p: Permission) => boolean) => bulkOf(vms, can, VM_ACTIONS);
const operate = (p: Permission) => p === "hyperv.operate" || p === "hyperv.view";
const keys = (vm: VmRow, can: (p: Permission) => boolean = all) => vmActions(vm, can, VM_ACTIONS).map((a) => a.key);

describe("the lifecycle menu", () => {
  it("offers each action for the states it fits", () => {
    expect(keys(row(G1, "a", { state: "off" }))).toEqual(["start", "delete"]);
    expect(keys(row(G1, "a", { state: "saved" }))).toEqual(["start"]);
    expect(keys(row(G1, "a", { state: "running" }))).toEqual(["pause", "save", "shutdown", "restart", "turn_off", "reset"]);
    expect(keys(row(G1, "a", { state: "paused" }))).toEqual(["resume", "save", "turn_off"]);
    expect(keys(row(G1, "a", { state: "running_critical" }))).toEqual(["turn_off", "reset"]);
    expect(keys(row(G1, "a", { state: "starting" }))).toEqual([]);
    expect(keys(row(G1, "a", { state: "off_critical" }))).toEqual([]);
  });

  it("offers a Technician everything but Delete", () => {
    expect(keys(row(G1, "a", { state: "off" }), operate)).toEqual(["start"]);
    expect(keys(row(G1, "a", { state: "running" }), operate)).toContain("turn_off");
  });

  it("offers a clustered VM nothing, and an incomplete one only Delete", () => {
    expect(keys(row(G1, "a", { state: "running", clustered: true }))).toEqual([]);
    expect(keys(row(G1, "a", { state: "off", incomplete: true }))).toEqual(["delete"]);
  });

  it("puts the tier on each action, and only tier 1 is bulk", () => {
    const tier = Object.fromEntries(VM_ACTIONS.map((a) => [a.key, a.tier]));
    expect(tier).toEqual({ start: 1, resume: 1, pause: 1, save: 1, shutdown: 2, restart: 2, turn_off: 3, reset: 3, delete: 3 });
    for (const a of VM_ACTIONS) expect(!!a.bulk).toBe(a.tier === 1);
    expect(bulkActions([row(G1, "a", { state: "running" }), row(G2, "b", { state: "running" })], all).map((a) => a.key)).toEqual(["pause", "save"]);
    expect(bulkActions([row(G1, "a", { state: "off" }), row(G2, "b", { state: "running" })], all)).toEqual([]);
    expect(bulkActions([row(G1, "a", { state: "off" }), row(G2, "b", { state: "saved" })], all).map((a) => a.key)).toEqual(["start"]);
  });

  it("has a sentence for each refusal a lifecycle script prints", () => {
    for (const code of ["no_integration", "hypervisor_not_running", "vm_running", "replication_enabled"]) expect(HYPERV_REFUSALS[code]).toBeTruthy();
  });
});

const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });
const SESSION = sessionView({ isSuperAdmin: false, permissions: ["hyperv.view", "hyperv.operate", "hyperv.destroy"] });
const action = (key: string) => VM_ACTIONS.find((a) => a.key === key)!;

function install(refuse: Record<string, { code: string; message: string }> = {}) {
  const runs: Record<string, FakeRequest> = {};
  return {
    runs,
    api: installFakeApi({
      ...baseRoutes(SESSION),
      "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
        const body = req.body as { params: { vmId: string } };
        const id = `${req.params.action}|${body.params.vmId}`;
        runs[id] = req;
        return ok({ jobId: "j", runId: id, action: req.params.action, status: "queued", expiresAt: "2026-12-05T11:00:00Z" });
      },
      "GET /winmod/runs/:id": (req: FakeRequest) => {
        const [name] = req.params.id!.split("|");
        const refused = refuse[req.params.id!];
        if (refused) return ok({ runId: req.params.id, deviceId: "d1", action: name, version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: false, failure: refused });
        const data = name === "hyperv.vm_delete"
          ? { done: true, deleted: ["C:\\HyperV\\a\\a.vhdx"], kept: [{ path: "C:\\HyperV\\base.vhdx", reason: "shared" }], folderRemoved: true, truncated: false }
          : { done: name !== "hyperv.vm_shutdown", jobId: "", row: { state: name === "hyperv.vm_shutdown" ? "stopping" : "running" } };
        return ok({ runId: req.params.id, deviceId: "d1", action: name, version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: true, data });
      },
    }),
  };
}

describe("the lifecycle dialogs", () => {
  it("runs a tier 1 action for each selected VM, one request each, and says a refusal for the one it hit", async () => {
    const { runs } = install({ [`hyperv.vm_start|${G2}`]: { code: "hypervisor_not_running", message: "raw" } });
    const Dialog = action("start").dialog;
    renderWithProviders(<Dialog device={HOST} vm={row(G1, "hv-guest-1")} vms={[row(G1, "hv-guest-1"), row(G2, "hv-guest-2")]} onClose={() => {}} />);
    expect(await screen.findByText(/hv-guest-2/)).toBeInTheDocument();
    await waitFor(() => expect(screen.getByText(/The hypervisor is not running on this computer/)).toBeInTheDocument());
    expect(screen.getByText(/Now running/)).toBeInTheDocument();
    expect(Object.keys(runs).sort()).toEqual([`hyperv.vm_start|${G1}`, `hyperv.vm_start|${G2}`].sort());
    // Tier 1 sends no confirmation.
    expect(Object.values(runs).every((r) => (r.body as { confirm?: string }).confirm === undefined)).toBe(true);
  });

  it("asks for the VM's name before a shut down and sends it as the confirmation", async () => {
    const { runs } = install();
    const Dialog = action("shutdown").dialog;
    renderWithProviders(<Dialog device={HOST} vm={row(G1, "hv-guest-1", { state: "running" })} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    const confirm = within(dialog).getByRole("button", { name: "Shut down" });
    expect(confirm).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox"), "hv-guest-1");
    await userEvent.click(confirm);
    await waitFor(() => expect(Object.keys(runs)).toHaveLength(1));
    expect(Object.values(runs)[0]!.body).toEqual({ params: { vmId: G1, vmName: "hv-guest-1" }, confirm: "hyperv.vm_shutdown:hv-guest-1" });
  });

  it("shows the refusal of a guest with no Shutdown service in plain words", async () => {
    install({ [`hyperv.vm_shutdown|${G1}`]: { code: "no_integration", message: "raw" } });
    const Dialog = action("shutdown").dialog;
    renderWithProviders(<Dialog device={HOST} vm={row(G1, "hv-guest-1", { state: "running" })} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "hv-guest-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Shut down" }));
    expect(await within(dialog).findByText(/Shutdown integration service is off or not answering/)).toBeInTheDocument();
  });

  it("deletes with the files only when asked, and lists what it kept", async () => {
    const { runs } = install();
    const Dialog = action("delete").dialog;
    renderWithProviders(<Dialog device={HOST} vm={row(G1, "hv-guest-1")} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "hv-guest-1");
    await userEvent.click(within(dialog).getByRole("checkbox"));
    await userEvent.click(within(dialog).getByRole("button", { name: "Delete" }));
    expect(await screen.findByText("hv-guest-1 is deleted")).toBeInTheDocument();
    expect(screen.getByText("C:\\HyperV\\base.vhdx")).toBeInTheDocument();
    expect(screen.getByText(/another virtual machine or checkpoint uses it/)).toBeInTheDocument();
    expect(Object.values(runs)[0]!.body).toEqual({ params: { vmId: G1, vmName: "hv-guest-1", deleteFiles: true }, confirm: "hyperv.vm_delete:hv-guest-1" });
  });

  it("shows a refusal that arrives as an HTTP error", async () => {
    installFakeApi({ ...baseRoutes(SESSION), "POST /devices/:id/winmod/:action": () => fail(409, "clustered_vm", "This virtual machine is clustered.") });
    const Dialog = action("start").dialog;
    renderWithProviders(<Dialog device={HOST} vm={row(G1, "hv-guest-1")} onClose={() => {}} />);
    expect(await screen.findByText(/This virtual machine is clustered/)).toBeInTheDocument();
  });
});
