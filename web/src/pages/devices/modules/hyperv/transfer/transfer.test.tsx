import { DISK_ACTIONS } from "../storage/diskActions";
import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { HYPERV_REFUSALS } from "../refusals";
import type { VmRow } from "../types";
import { VM_ACTIONS, VM_TOOLBAR, vmActions } from "../vmRegistry";
import { CHECKPOINT_NODE_ACTIONS } from "../checkpoints/nodeActions";
import { blockingProblems, diskStateText, importBlocked, incompatibilityText, type ImportCheck } from "./incompat";
import { transferText } from "./useTransfer";

const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const row = (extra: Partial<VmRow> = {}): VmRow => ({
  id: G1, name: "web-1", state: "off", generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false, biosSerial: "", macs: [], ...extra,
});
const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });
const SESSION = sessionView({ isSuperAdmin: false, permissions: ["hyperv.view", "hyperv.operate", "hyperv.manage"] });
const TECH = (p: string) => p === "hyperv.view" || p === "hyperv.operate";
const ADMIN = (p: string) => p !== "hyperv.destroy";

const CHECK: ImportCheck = {
  opId: "o", name: "web-1", id: G1, generation: 2, version: "12.0", root: "D:\\Export\\web-1", vmcx: "D:\\Export\\web-1\\Virtual Machines\\x.vmcx", idInUse: false,
  disks: [{ kind: "disk", name: "web-1.vhdx", path: "D:\\Export\\web-1\\Virtual Hard Disks\\web-1.vhdx", state: "repointed" }],
  adapters: [{ name: "Network Adapter", switchId: "s", switchMissing: true }],
  problems: [{ code: 33012, message: "Could not find Ethernet switch 'LAN'.", kind: "adapter" }],
};

describe("the transfer entries", () => {
  it("offers Export and Move storage to who may manage, not to a Technician, and not for a clustered or half-made VM", () => {
    const keys = (vm: VmRow, can: (p: string) => boolean) => vmActions(vm, can as never, VM_ACTIONS).map((a) => a.key);
    expect(keys(row(), ADMIN)).toContain("export");
    expect(keys(row(), ADMIN)).toContain("move_storage");
    expect(keys(row({ state: "running" }), ADMIN)).toEqual(expect.arrayContaining(["export", "move_storage"]));
    expect(keys(row(), TECH)).not.toContain("export");
    expect(keys(row({ clustered: true }), ADMIN)).not.toContain("export");
    expect(keys(row({ incomplete: true }), ADMIN)).not.toContain("move_storage");
  });
  it("puts the tiers: export 1, move 2; the import button and the checkpoint entry exist", () => {
    expect(VM_ACTIONS.find((a) => a.key === "export")!.tier).toBe(1);
    expect(VM_ACTIONS.find((a) => a.key === "move_storage")!.tier).toBe(2);
    expect(VM_TOOLBAR.find((a) => a.key === "import")!.label).toBe("Import");
    expect(CHECKPOINT_NODE_ACTIONS.find((a) => a.key === "export")!.label).toBe("Export...");
  });
  it("has a sentence for each refusal the scripts print", () => {
    for (const c of ["staging_path", "import_disk_outside", "import_incompatible", "import_changed", "version_unsupported", "same_folder"]) expect(HYPERV_REFUSALS[c]).toBeTruthy();
    expect(transferText({ code: "exists", message: "That folder is not empty." })).toBe("That folder is not empty.");
    expect(transferText({ code: "path_refused", message: "x" })).toBe(HYPERV_REFUSALS.path_refused);
  });
});

describe("incompatibilities", () => {
  it("turns known Hyper-V numbers into a sentence and shows an unknown one with its number", () => {
    expect(incompatibilityText({ code: 33012, message: "x" })).toMatch(/switch this computer does not have/);
    expect(incompatibilityText({ code: 40010, message: "x" })).toMatch(/not where it says/);
    expect(incompatibilityText({ code: 99999, message: "Odd." })).toBe("Hyper-V reports a problem (code 99999): Odd.");
    expect(incompatibilityText({ code: 99999, message: "" })).toBe("Hyper-V reports a problem (code 99999).");
  });
  it("blocks on a disk that cannot be used or a problem that is not an adapter's, and not on a missing switch", () => {
    expect(importBlocked(CHECK)).toBe(false);
    expect(blockingProblems(CHECK.problems)).toEqual([]);
    expect(importBlocked({ ...CHECK, disks: [{ kind: "disk", name: "a.vhdx", path: "", state: "outside" }] })).toBe(true);
    expect(importBlocked({ ...CHECK, disks: [{ kind: "disk", name: "a.vhdx", path: "", state: "in_use" }] })).toBe(true);
    expect(importBlocked({ ...CHECK, problems: [{ code: 1, message: "m", kind: "other" }] })).toBe(true);
    expect(diskStateText("outside")).toMatch(/never attached/);
    expect(diskStateText("weird")).toMatch(/Hyper-V reports a problem/);
  });
});

function install(check: ImportCheck = CHECK) {
  const runs: Record<string, FakeRequest> = {};
  const fake = installFakeApi({
    ...baseRoutes(SESSION),
    "GET /devices": () => ok({ items: [device("d2", "FILES1", { platform: "windows" })], next: null }),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) => {
      const data =
        req.params.action === "hyperv.switch_list"
          ? { switches: [{ id: "sw1", name: "LAN", type: "external", boundAdapter: "", allowManagementOS: true, vmCount: 1, notes: "", embeddedTeaming: false }], adapters: [], clusterNode: false }
          : req.params.action === "hyperv.status"
            ? { volumes: [{ path: "D:\\", freeBytes: 5e11, sizeBytes: 1e12 }] }
            : { disks: [{ vhd: { fileSizeBytes: 2 ** 30 } }], memoryAssigned: 0 };
      return ok({ action: req.params.action, takenAt: "2026-12-05T10:00:00Z", stale: false, data, refreshing: false, offline: false });
    },
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs[req.params.action!] = req;
      return ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-12-05T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) => {
      const a = req.params.id!;
      const share = { name: "web-1", id: G1, generation: 2, idInUse: false, files: 4, totalBytes: 3 << 20, encryption: "plain", missing: [] };
      const data = a === "hyperv.import_share_check" ? share : a === "hyperv.import_check" ? check : { opId: "o", jobId: null, state: "running", revision: 3, epoch: 1, alreadyStarted: false };
      return ok({ runId: a, deviceId: "d1", action: a, version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: true, data });
    },
  } as Parameters<typeof installFakeApi>[0]);
  // The fake API itself, for a test that changes an answer; not enumerable, so the runs stay a list of requests.
  return Object.defineProperty(runs, "fake", { value: fake }) as Record<string, FakeRequest> & { fake: typeof fake };
}

describe("the dialogs", () => {
  it("exports with one request that carries the VM, the folder, the size and a fresh operation ID, and no confirmation", async () => {
    const runs = install();
    const Dialog = VM_ACTIONS.find((a) => a.key === "export")!.dialog;
    renderWithProviders(<Dialog device={HOST} vm={row()} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Export" });
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Export into this folder" }), "D:\\Export");
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.vm_export"]).toBeDefined());
    const body = runs["hyperv.vm_export"]!.body as { params: Record<string, unknown>; confirm?: string };
    expect(body.confirm).toBeUndefined();
    expect(body.params).toMatchObject({ vmId: G1, vmName: "web-1", path: "D:\\Export" });
    expect(body.params.opId).toMatch(/^[0-9a-f-]{36}$/);
    expect(typeof body.params.sizeMb).toBe("number");
  });

  it("offers Create this folder only after a refusal that says the folder is missing, and then asks for it", async () => {
    const sent: unknown[] = [];
    const api = install();
    api.fake.on("GET /winmod/runs/:id", (req: FakeRequest) => {
      const made = (api["hyperv.vm_export"]?.body as { params?: { createFolder?: boolean } } | undefined)?.params?.createFolder === true;
      sent.push(made);
      return ok({
        runId: req.params.id, deviceId: "d1", action: "hyperv.vm_export", version: 1, finishedAt: "2026-12-05T10:00:00Z", status: made ? "succeeded" : "failed", ok: made,
        ...(made ? { data: { opId: "o", state: "running" } } : { failure: { code: "folder_missing", message: "That folder does not exist. Create it first, or pick another." } }),
      });
    });
    const Dialog = VM_ACTIONS.find((a) => a.key === "export")!.dialog;
    renderWithProviders(<Dialog device={HOST} vm={row()} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Export into this folder" }), "D:\\New");
    expect(within(dialog).queryByRole("checkbox", { name: "Create this folder" })).toBeNull();
    await userEvent.click(within(dialog).getByRole("button", { name: "Export" }));
    await userEvent.click(await within(dialog).findByRole("checkbox", { name: "Create this folder" }));
    await userEvent.click(within(dialog).getByRole("button", { name: "Export" }));
    await waitFor(() => expect(sent).toEqual([false, true]));
  });
  it("asks for the VM's name before a move and sends it as the confirmation", async () => {
    const runs = install();
    const Dialog = VM_ACTIONS.find((a) => a.key === "move_storage")!.dialog;
    renderWithProviders(<Dialog device={HOST} vm={row({ state: "running" })} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Move" });
    await userEvent.type(within(dialog).getByRole("textbox", { name: "New folder" }), "E:\\VMs\\web-1");
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Virtual machine name" }), "web-1");
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.vm_move_storage"]).toBeDefined());
    expect((runs["hyperv.vm_move_storage"]!.body as { confirm: string }).confirm).toBe("hyperv.vm_move_storage:web-1");
  });

  it("moves the configuration alone when asked, and reserves no room for the disks", async () => {
    const runs = install();
    const Dialog = VM_ACTIONS.find((a) => a.key === "move_storage")!.dialog;
    renderWithProviders(<Dialog device={HOST} vm={row({ state: "running" })} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.click(within(dialog).getByText("Configuration only"));
    expect(within(dialog).getByText(/The disks stay where they are/)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByRole("textbox", { name: "New folder" }), "E:\\VMs\\web-1");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Virtual machine name" }), "web-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Move" }));
    await waitFor(() => expect(runs["hyperv.vm_move_storage"]).toBeDefined());
    expect((runs["hyperv.vm_move_storage"]!.body as { params: Record<string, unknown> }).params).toMatchObject({ scope: "config", sizeMb: 0 });
  });

  it("moves one disk of a machine, named by its drive and its file", async () => {
    const runs = install();
    const target = {
      disk: { id: "d:\\vms\\a.vhdx", name: "a.vhdx", path: "D:\\VMs\\a.vhdx", kind: "vhdx" as const, modified: null, fileSizeBytes: 3 << 20, format: "vhdx", type: "dynamic", sizeBytes: 1 << 30, minimumSizeBytes: null, parentPath: "", attached: true, readable: true, users: [], unused: false },
      drive: { vm: { id: "g1", name: "web-1", state: "running", generation: 2 }, controller: "scsi", number: 0, location: 1 },
    };
    const move = DISK_ACTIONS.find((a) => a.key === "move")!;
    expect(move.when(target)).toBe(true);
    expect(move.when({ disk: target.disk })).toBe(false);
    renderWithProviders(<move.dialog device={HOST} target={target} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Move" });
    await userEvent.type(within(dialog).getByRole("textbox", { name: "New folder" }), "E:\\Disks");
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Virtual machine name" }), "web-1");
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.vhd_move"]).toBeDefined());
    const body = runs["hyperv.vhd_move"]!.body as { confirm: string; params: Record<string, unknown> };
    expect(body.confirm).toBe("hyperv.vhd_move:web-1");
    expect(body.params).toMatchObject({ vmId: "g1", controller: "scsi", number: 0, location: 1, diskPath: "D:\\VMs\\a.vhdx", path: "E:\\Disks", sizeMb: 3 });
  });

  it("imports in steps: check first, the missing switch mapped, the name typed, then one request", async () => {
    const runs = install();
    const Dialog = VM_TOOLBAR.find((a) => a.key === "import")!.dialog;
    renderWithProviders(<Dialog device={HOST} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Folder of the exported virtual machine" }), "D:\\Export\\web-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Check this folder" }));
    expect(await within(dialog).findByText(/switch this computer does not have/)).toBeInTheDocument();
    expect(runs["hyperv.import_check"]).toBeDefined();
    const go = within(dialog).getByRole("button", { name: "Import" });
    expect(go).toBeDisabled();
    await userEvent.selectOptions(await within(dialog).findByRole("combobox", { name: "Switch" }), "sw1");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Virtual machine name" }), "web-1");
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.vm_import"]).toBeDefined());
    const body = runs["hyperv.vm_import"]!.body as { params: Record<string, unknown>; confirm: string };
    expect(body.confirm).toBe("hyperv.vm_import:web-1");
    expect(body.params).toMatchObject({ path: "D:\\Export\\web-1", vmName: "web-1", mode: "register", switchId: "sw1" });
  });

  it("offers a new ID only when the ID is in use, and refuses to import a disk from outside the folder", async () => {
    install({ ...CHECK, idInUse: true, adapters: [], problems: [], disks: [{ kind: "disk", name: "a.vhdx", path: "", state: "outside" }] });
    const Dialog = VM_TOOLBAR.find((a) => a.key === "import")!.dialog;
    renderWithProviders(<Dialog device={HOST} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Folder of the exported virtual machine" }), "D:\\Export\\web-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Check this folder" }));
    expect(await within(dialog).findByText(/cannot be imported from this folder/)).toBeInTheDocument();
    expect(within(dialog).getByRole("radio", { name: /Keep its ID/ })).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Virtual machine name" }), "web-1");
    expect(within(dialog).getByRole("button", { name: "Import" })).toBeDisabled();
  });
});

describe("export to a share and import with a copy", () => {
  async function chooseShare(dialog: HTMLElement, label: string) {
    await userEvent.selectOptions(await within(dialog).findByRole("combobox", { name: "Computer that serves the share" }), "d2");
    await userEvent.type(within(dialog).getByRole("textbox", { name: label }), "exports\\web-1");
  }

  it("exports to a share only with the computer, the path and the VM's name typed, and sends the confirmation", async () => {
    const runs = install();
    const Dialog = VM_ACTIONS.find((a) => a.key === "export")!.dialog;
    renderWithProviders(<Dialog device={HOST} vm={row()} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.click(within(dialog).getByText("A share on another computer"));
    const go = within(dialog).getByRole("button", { name: "Export" });
    expect(go).toBeDisabled();
    await chooseShare(dialog, "Folder on the share to export into");
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Virtual machine name" }), "web-1");
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.vm_export_share"]).toBeDefined());
    const body = runs["hyperv.vm_export_share"]!.body as { params: Record<string, unknown>; confirm: string };
    expect(body.confirm).toBe("hyperv.vm_export_share:web-1");
    expect(body.params).toMatchObject({ vmId: G1, path: "\\\\FILES1\\exports\\web-1", shareDeviceId: "d2" });
  });

  it("checks the export on the share, then copies and imports it", async () => {
    const runs = install();
    const Dialog = VM_TOOLBAR.find((a) => a.key === "import")!.dialog;
    renderWithProviders(<Dialog device={HOST} onClose={() => {}} />);
    await userEvent.click(within(await screen.findByRole("dialog")).getByText("A share, with a copy"));
    // The copy's wizard is a dialog of its own.
    const dialog = screen.getByRole("dialog");
    await chooseShare(dialog, "Folder of the exported virtual machine on the share");
    await userEvent.click(within(dialog).getByRole("button", { name: "Check this export" }));
    expect(await within(dialog).findByText("Connection not encrypted")).toBeInTheDocument();
    const check = runs["hyperv.import_share_check"]!.body as { params: Record<string, unknown> };
    expect(check.params).not.toHaveProperty("opId");
    const go = within(dialog).getByRole("button", { name: "Copy and import" });
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Copy into this folder" }), "D:\\VMs");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Virtual machine name" }), "web-1");
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.vm_import"]).toBeDefined());
    const body = runs["hyperv.vm_import"]!.body as { params: Record<string, unknown>; confirm: string };
    expect(body.confirm).toBe("hyperv.vm_import:web-1");
    expect(body.params).toMatchObject({ mode: "copy", idMode: "register", destination: "D:\\VMs", shareDeviceId: "d2", vmName: "web-1", sizeMb: 3 });
  });
});
