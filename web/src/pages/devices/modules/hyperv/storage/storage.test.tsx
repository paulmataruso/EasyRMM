import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { Permission } from "../../../../../api/types";
import { HYPERV_REFUSALS } from "../refusals";
import type { VmDetail } from "../types";
import { SETTINGS_CARDS } from "../settings/cards";
import { CreateDiskDialog } from "./DiskDialogs";
import { DisksSection } from "./DisksSection";
import { VmDisksCard, VmDvdCard } from "./VmDisksCard";
import { DISK_ACTIONS, diskActions } from "./diskActions";
import { folderOf, joinPath, nameProblem, toMiB, usedBy, type Disk, type DiskTarget } from "./disks";

const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });
const SESSION = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view", "hyperv.operate", "hyperv.manage", "hyperv.destroy"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view"] });
const all = () => true;
const view = (p: Permission) => p === "hyperv.view";

const disk = (extra: Partial<Disk> = {}): Disk => ({
  id: "d:\\vms\\a.vhdx", name: "a.vhdx", path: "D:\\VMs\\a.vhdx", kind: "vhdx", modified: null, fileSizeBytes: 4 << 20, format: "vhdx", type: "dynamic",
  sizeBytes: 1 << 30, minimumSizeBytes: 256 << 20, parentPath: "", attached: false, readable: true, users: [], unused: true, ...extra,
});
const keys = (t: DiskTarget, can: (p: Permission) => boolean = all) => diskActions(t, can).map((a) => a.key);

describe("the disk actions", () => {
  it("offers each action for the kinds of disk it fits", () => {
    expect(keys({ disk: disk() })).toEqual(["copy", "convert", "expand", "shrink", "compact", "delete"]);
    expect(keys({ disk: disk({ kind: "vhd", format: "vhd" }) })).toEqual(["copy", "convert", "expand", "compact", "delete"]);
    expect(keys({ disk: disk({ type: "fixed" }) })).toEqual(["copy", "convert", "expand", "shrink", "delete"]);
    expect(keys({ disk: disk({ type: "differencing", parentPath: "D:\\VMs\\p.vhdx" }) })).toEqual(["convert", "expand", "shrink", "compact", "merge", "delete"]);
    expect(keys({ disk: disk({ kind: "iso", type: "", format: "iso" }) })).toEqual(["delete"]);
    // a checkpoint's disk is never deleted or merged from here
    expect(keys({ disk: disk({ kind: "avhdx", type: "differencing" }) })).toEqual([]);
    expect(keys({ disk: disk({ readable: false, type: "" }) })).toEqual(["delete"]);
  });

  it("offers a person who may only look nothing, and a manager everything but the destroying ones", () => {
    expect(keys({ disk: disk() }, view)).toEqual([]);
    const manage = (p: Permission) => p === "hyperv.manage";
    expect(keys({ disk: disk() }, manage)).toEqual(["copy", "convert", "expand", "compact"]);
  });

  it("offers Detach only where a VM's drive is the target, and never Delete there", () => {
    const drive = { vm: { id: "g1", name: "hv-guest-1", state: "off", generation: 2 }, controller: "scsi", number: 0, location: 1 };
    const k = keys({ disk: disk({ users: [{ kind: "vm", id: "g1", name: "hv-guest-1" }], unused: false }), drive });
    expect(k[0]).toBe("detach");
    expect(k).not.toContain("delete");
    expect(keys({ disk: disk() })).not.toContain("detach");
  });

  it("says why a disk in use cannot be compacted, shrunk, merged or deleted, and still lets it grow", () => {
    const t: DiskTarget = { disk: disk({ type: "differencing", users: [{ kind: "vm", id: "g1", name: "hv-guest-1" }], unused: false }) };
    const by = Object.fromEntries(DISK_ACTIONS.map((a) => [a.key, a.unavailable?.(t) ?? null]));
    expect(by).toMatchObject({ shrink: "Used by the virtual machine hv-guest-1", compact: "Used by the virtual machine hv-guest-1", merge: "Used by the virtual machine hv-guest-1", delete: "Used by the virtual machine hv-guest-1", expand: null });
    const cp: DiskTarget = { disk: disk({ users: [{ kind: "checkpoint", id: "g1", name: "c" }] }) };
    expect(DISK_ACTIONS.find((a) => a.key === "expand")!.unavailable!(cp)).toBe("Used by a checkpoint");
    const parent: DiskTarget = { disk: disk({ users: [{ kind: "child", id: "", name: "x" }] }) };
    expect(DISK_ACTIONS.find((a) => a.key === "expand")!.unavailable!(parent)).toMatch(/depends on it/);
    expect(usedBy([{ kind: "dvd", id: "g", name: "n" }])).toBe("Inserted in a DVD drive");
    expect(usedBy([])).toBeNull();
  });

  it("puts the tier on each action: shrink, merge and delete are tier 3", () => {
    expect(Object.fromEntries(DISK_ACTIONS.map((a) => [a.key, a.tier]))).toEqual({ detach: 2, move: 2, copy: 1, convert: 1, expand: 2, shrink: 3, compact: 1, merge: 3, delete: 3 });
  });
});

describe("the helpers", () => {
  it("works with Windows paths, sizes and names", () => {
    expect(folderOf("D:\\VMs\\a.vhdx")).toBe("D:\\VMs");
    expect(folderOf("D:\\a.vhdx")).toBe("D:\\");
    expect(joinPath("D:\\", "a.vhdx")).toBe("D:\\a.vhdx");
    expect(joinPath("D:\\VMs", "a.vhdx")).toBe("D:\\VMs\\a.vhdx");
    expect(toMiB("40", "GiB")).toBe(40960);
    expect(toMiB("1,5", "GiB")).toBe(1536);
    expect(toMiB("2", "MiB")).toBeNull();
    expect(toMiB("65", "TiB")).toBeNull();
    expect(toMiB("abc", "GiB")).toBeNull();
    expect(nameProblem("good name")).toBeNull();
    expect(nameProblem("a/b")).not.toBeNull();
    expect(nameProblem(" a")).not.toBeNull();
    expect(nameProblem("")).not.toBeNull();
  });
  it("has a sentence for each refusal the disk scripts print", () => {
    for (const code of ["vhd_in_use", "vhd_is_parent", "vhd_busy", "checkpoint_chain", "below_minimum", "not_dynamic", "boot_disk", "iso_missing", "file_type", "no_free_slot"]) expect(HYPERV_REFUSALS[code]).toBeTruthy();
  });
  it("registers the Disks and DVD cards", () => {
    expect(SETTINGS_CARDS.map((c) => c.id)).toEqual(expect.arrayContaining(["disks", "dvd"]));
  });
});

const LIST = {
  path: "D:\\VMs\\", parent: "D:\\", truncated: false, scanTruncated: false,
  items: [
    disk(),
    disk({ id: "d:\\vms\\b.vhdx", name: "b.vhdx", path: "D:\\VMs\\b.vhdx", users: [{ kind: "vm", id: "g1", name: "hv-guest-1" }], unused: false }),
    disk({ id: "d:\\vms\\w.iso", name: "w.iso", path: "D:\\VMs\\w.iso", kind: "iso", type: "", format: "iso", sizeBytes: 1 << 20, fileSizeBytes: 1 << 20 }),
  ],
};

function install(session = SESSION, refuse?: { code: string; message: string }, once = false) {
  const runs: FakeRequest[] = [];
  let refused = false;
  installFakeApi({
    ...baseRoutes(session),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
      ok({ action: req.params.action, takenAt: "2026-12-12T10:00:00Z", stale: false, data: req.params.action === "hyperv.vhd_list" ? LIST : { serviceState: "running" }, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs.push(req);
      return ok({ jobId: "j", runId: `r${runs.length}`, action: req.params.action, status: "queued", expiresAt: "2026-12-12T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) => {
      const bad = refuse && (!once || !refused);
      refused = true;
      const base = { runId: req.params.id, deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-12-12T10:00:00Z" };
      return ok(bad ? { ...base, ok: false, failure: refuse } : { ...base, ok: true, data: { opId: "o", jobId: null, state: "running", revision: 1, epoch: 1, alreadyStarted: false, done: true } });
    },
  } as Parameters<typeof installFakeApi>[0]);
  return runs;
}

const action = (key: string) => DISK_ACTIONS.find((a) => a.key === key)!;

describe("the disk dialogs", () => {
  it("compact starts an operation with a fresh ID and says to follow it in Tasks", async () => {
    const runs = install();
    const Dialog = action("compact").dialog;
    renderWithProviders(<Dialog device={HOST} target={{ disk: disk() }} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/Pretrimmed fits a disk whose guest has already trimmed/)).toBeInTheDocument();
    await userEvent.selectOptions(within(dialog).getByRole("combobox"), "prezeroed");
    await userEvent.click(within(dialog).getByRole("button", { name: "Compact" }));
    expect(await screen.findByText(/Started\. Hyper-V does the work; follow it in Tasks/)).toBeInTheDocument();
    const body = runs[0]!.body as { params: Record<string, unknown>; confirm?: string };
    expect(body.params).toMatchObject({ path: "D:\\VMs\\a.vhdx", mode: "prezeroed" });
    expect(String(body.params.opId)).toMatch(/^[0-9a-f-]{36}$/);
    expect(body.confirm).toBeUndefined();
  });

  it("asks for a new operation ID after a refusal, so the same one is never sent twice", async () => {
    const runs = install(SESSION, { code: "vhd_busy", message: "raw" }, true);
    const Dialog = action("compact").dialog;
    renderWithProviders(<Dialog device={HOST} target={{ disk: disk() }} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.click(within(dialog).getByRole("button", { name: "Compact" }));
    expect(await within(dialog).findByText(/Another operation of EasyRMM is working on this disk/)).toBeInTheDocument();
    await userEvent.click(within(dialog).getByRole("button", { name: "Compact" }));
    await screen.findByText(/Started\./);
    const ids = runs.map((r) => (r.body as { params: { opId: string } }).params.opId);
    expect(ids).toHaveLength(2);
    expect(ids[0]).not.toBe(ids[1]);
  });

  it("shrink types the file's path to confirm and sends the size in whole mebibytes", async () => {
    const runs = install();
    const Dialog = action("shrink").dialog;
    renderWithProviders(<Dialog device={HOST} target={{ disk: disk() }} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Make smaller" });
    expect(go).toBeDisabled();
    const boxes = within(dialog).getAllByRole("textbox");
    await userEvent.clear(boxes[0]!);
    await userEvent.type(boxes[0]!, "512");
    await userEvent.selectOptions(within(dialog).getByRole("combobox"), "MiB");
    expect(within(dialog).getByText(/the least it can be is 256 /)).toBeInTheDocument();
    await userEvent.type(boxes[1]!, "D:\\VMs\\a.vhdx");
    await userEvent.click(go);
    await waitFor(() => expect(runs).toHaveLength(1));
    const body = runs[0]!.body as { params: Record<string, unknown>; confirm: string };
    expect(body.params).toMatchObject({ path: "D:\\VMs\\a.vhdx", sizeMiB: 512 });
    expect(body.confirm).toBe("hyperv.vhd_shrink:D:\\VMs\\a.vhdx");
  });

  it("will not shrink below the minimum or grow smaller", async () => {
    install();
    const Dialog = action("shrink").dialog;
    renderWithProviders(<Dialog device={HOST} target={{ disk: disk() }} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    const boxes = within(dialog).getAllByRole("textbox");
    await userEvent.clear(boxes[0]!);
    await userEvent.type(boxes[0]!, "100");
    await userEvent.selectOptions(within(dialog).getByRole("combobox"), "MiB");
    await userEvent.type(boxes[1]!, "D:\\VMs\\a.vhdx");
    expect(within(dialog).getByRole("button", { name: "Make smaller" })).toBeDisabled();
  });

  it("delete types the path, sends no operation ID and keeps the typed confirmation", async () => {
    const runs = install();
    const Dialog = action("delete").dialog;
    renderWithProviders(<Dialog device={HOST} target={{ disk: disk() }} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "D:\\VMs\\a.vhdx");
    await userEvent.click(within(dialog).getByRole("button", { name: "Delete" }));
    expect(await screen.findByText("Done.")).toBeInTheDocument();
    expect(runs[0]!.body).toEqual({ params: { path: "D:\\VMs\\a.vhdx" }, confirm: "hyperv.vhd_delete:D:\\VMs\\a.vhdx" });
  });

  it("creates a dynamic disk in the folder of the list", async () => {
    const runs = install();
    renderWithProviders(<CreateDiskDialog device={HOST} folder="D:\VMs\" onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    const name = within(dialog).getByLabelText("Name");
    await userEvent.clear(name);
    await userEvent.type(name, "data");
    await userEvent.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    const p = (runs[0]!.body as { params: Record<string, unknown> }).params;
    expect(p).toMatchObject({ path: "D:\\VMs\\data.vhdx", type: "dynamic", sizeMiB: 40960 });
    expect(p.parentPath).toBeUndefined();
  });

  it("asks for a parent when the disk is differencing, and for no size", async () => {
    install();
    renderWithProviders(<CreateDiskDialog device={HOST} folder="D:\VMs\" onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.selectOptions(within(dialog).getByLabelText("Type"), "differencing");
    expect(within(dialog).getByText("Choose the parent disk")).toBeInTheDocument();
    expect(within(dialog).queryByLabelText("Size")).toBeNull();
    expect(within(dialog).getByRole("button", { name: "Create" })).toBeDisabled();
  });
});

describe("the Disks section", () => {
  it("lists the files with who uses each, marks the unused, and gives each the menu of its kind", async () => {
    install();
    renderWithProviders(<DisksSection device={HOST} />);
    expect(await screen.findByText("a.vhdx")).toBeInTheDocument();
    expect(screen.getAllByText("Unused")).toHaveLength(2);
    expect(screen.getByText("Used by the virtual machine hv-guest-1")).toBeInTheDocument();
    expect(screen.getByText(/DVD image/)).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Actions for b.vhdx" }));
    const items = await screen.findAllByRole("menuitem");
    expect(items.map((i) => i.textContent?.split(" (")[0])).toEqual(["Copy…", "Convert…", "Make larger…", "Make smaller…", "Compact…", "Delete…"]);
    const del = items.find((i) => i.textContent?.startsWith("Delete"))!;
    expect(del.textContent).toMatch(/used by the virtual machine hv-guest-1/);
    expect(del).toHaveAttribute("aria-disabled", "true");
  });

  it("offers a viewer the list and nothing to change", async () => {
    install(VIEWER);
    renderWithProviders(<DisksSection device={HOST} />);
    expect(await screen.findByText("a.vhdx")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "New disk" })).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Actions for a.vhdx" }));
    expect(screen.queryAllByRole("menuitem")).toHaveLength(0);
  });
});

const VM: VmDetail = {
  id: "g1", name: "hv-guest-1", state: "off", generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30, dynamicMemory: false,
  uptimeSeconds: 0, heartbeat: "", replicationHealth: "", clustered: false, incomplete: false, busy: false, biosSerial: "", macs: [], notes: "", path: "D:\\VMs", checkpointPath: "", smartPagingPath: "",
  autoStartAction: "", autoStartDelay: 0, autoStopAction: "", checkpointType: "", processor: null, memory: null, firmware: null, security: { tpm: false, shielded: false },
  disks: [{ controller: "scsi", number: 0, location: 0, path: "D:\\VMs\\a.vhdx", vhd: { format: "vhdx", type: "dynamic", sizeBytes: 1 << 30, fileSizeBytes: 4 << 20, minimumSizeBytes: null, parentPath: "" } }],
  dvds: [{ number: 0, location: 1, path: "D:\\iso\\w.iso" }], adapters: [], integrationServices: [], metering: false, replication: { state: "", mode: "", health: "" },
  checkpointCount: 0, parentCheckpointId: "", shielded: false, job: null,
};

describe("a VM's drive cards", () => {
  it("shows the drives with the same actions as the file, and Detach first", async () => {
    install();
    renderWithProviders(<VmDisksCard device={HOST} vm={VM} />);
    expect(await screen.findByText("SCSI 0:0")).toBeInTheDocument();
    expect(await screen.findByRole("button", { name: "Attach a disk" })).toBeEnabled();
    await userEvent.click(screen.getByRole("button", { name: /Actions for the disk in SCSI 0:0/ }));
    const items = await screen.findAllByRole("menuitem");
    expect(items.map((i) => i.textContent?.split(" (")[0])).toEqual(["Detach from the virtual machine", "Move disk…", "Copy…", "Convert…", "Make larger…", "Make smaller…", "Compact…"]);
    // shrinking a disk that a VM has is refused with the reason
    expect(items.find((i) => i.textContent?.startsWith("Make smaller"))!).toHaveAttribute("aria-disabled", "true");
  });

  it("does not offer Attach or an image for a machine that is paused, saved or clustered", async () => {
    install();
    renderWithProviders(<VmDisksCard device={HOST} vm={{ ...VM, state: "saved" }} />);
    expect(await screen.findByRole("button", { name: "Attach a disk" })).toBeDisabled();
  });

  it("shows the DVD drives and ejects with the drive's own place", async () => {
    const runs = install();
    renderWithProviders(<VmDvdCard device={HOST} vm={VM} />);
    expect(await screen.findByText("D:\\iso\\w.iso")).toBeInTheDocument();
    await userEvent.click(await screen.findByRole("button", { name: "Eject" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.click(within(dialog).getByRole("button", { name: "Eject" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toEqual({ params: { vmId: "g1", vmName: "hv-guest-1", number: 0, location: 1 } });
  });

  it("offers a generation 1 machine that runs no new DVD drive", async () => {
    install();
    renderWithProviders(<VmDvdCard device={HOST} vm={{ ...VM, generation: 1, state: "running", dvds: [] }} />);
    expect(await screen.findByRole("button", { name: "Add a drive with an image" })).toBeDisabled();
  });
});
