import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { VmDetail } from "../types";
import { HYPERV_REFUSALS } from "../refusals";
import { VM_ACTIONS, VM_VIEWS, vmActions } from "../vmRegistry";
import { CheckpointsView } from "./CheckpointsView";
import { CHECKPOINT_NODE_ACTIONS } from "./nodeActions";
import { checkpointTypeText, defaultCheckpointName, snapshotTypeLabel } from "./text";
import { buildTree, type CheckpointRow } from "./tree";

const cp = (id: string, name: string, parentId = "", type = "standard"): CheckpointRow => ({ id, name, parentId, type, created: "2026-12-12T10:00:00Z" });

describe("the checkpoint tree", () => {
  it("builds levels from a flat list, keeps duplicate names apart and marks Now under its checkpoint", () => {
    const { nodes, nowAtRoot } = buildTree([cp("a", "same"), cp("b", "same", "a"), cp("c", "same", "b"), cp("d", "other", "a")], "c");
    expect(nodes.map((n) => [n.checkpoint.id, n.depth, n.hasChildren, n.isNow])).toEqual([
      ["a", 0, true, false],
      ["b", 1, true, false],
      ["c", 2, false, true],
      ["d", 1, false, false],
    ]);
    expect(nowAtRoot).toBe(false);
  });

  it("draws an orphan as a root, survives a loop and puts Now at the root when no node is it", () => {
    const orphan = buildTree([cp("a", "x", "gone"), cp("b", "y")], "");
    expect(orphan.nodes.map((n) => [n.checkpoint.id, n.depth])).toEqual([["a", 0], ["b", 0]]);
    expect(orphan.nowAtRoot).toBe(true);
    const loop = buildTree([cp("a", "x", "b"), cp("b", "y", "a"), cp("c", "z", "c")], "");
    expect(loop.nodes).toHaveLength(3);
  });

  it("handles the 500 a list may hold", () => {
    const list = Array.from({ length: 500 }, (_, i) => cp(`id${i}`, `n${i}`, i === 0 ? "" : `id${i - 1}`));
    const { nodes } = buildTree(list, "id499");
    expect(nodes).toHaveLength(500);
    expect(nodes[499]!.depth).toBe(499);
  });
});

describe("the checkpoint texts", () => {
  it("names the type from the enum, never from a localized text", () => {
    expect(checkpointTypeText("production")).toMatch(/Production checkpoints/);
    expect(checkpointTypeText("standard")).toMatch(/Standard checkpoints/);
    expect(checkpointTypeText("disabled")).toMatch(/turned off/);
    expect(snapshotTypeLabel("recovery")).toBe("Recovery");
    expect(snapshotTypeLabel("synced_replica")).toBe("Replica");
    expect(defaultCheckpointName(new Date(2026, 11, 12, 9, 5))).toBe("EasyRMM 2026-12-12 09-05");
  });

  it("has a sentence for each refusal a checkpoint script prints", () => {
    for (const code of ["checkpoints_disabled", "checkpoint_renamed", "replica_checkpoint"]) expect(HYPERV_REFUSALS[code]).toBeTruthy();
  });
});

describe("the registries", () => {
  it("adds the Checkpoints view and one tier 1 Create checkpoint to the VM menu", () => {
    expect(VM_VIEWS.map((v) => v.id)).toContain("checkpoints");
    const create = VM_ACTIONS.find((a) => a.key === "checkpoint_create")!;
    expect(create.tier).toBe(1);
    expect(create.permission).toBe("hyperv.operate");
    const vm = { clustered: false, incomplete: false } as Parameters<typeof vmActions>[0];
    expect(vmActions(vm, () => true).map((a) => a.key)).toContain("checkpoint_create");
    expect(vmActions({ ...vm, clustered: true }, () => true).map((a) => a.key)).not.toContain("checkpoint_create");
  });

  it("makes apply and delete destroy-tier 3 and rename tier 1", () => {
    const by = Object.fromEntries(CHECKPOINT_NODE_ACTIONS.map((a) => [a.key, [a.permission, a.tier]]));
    expect(by).toMatchObject({ rename: ["hyperv.operate", 1], apply: ["hyperv.destroy", 3], delete: ["hyperv.destroy", 3], delete_subtree: ["hyperv.destroy", 3] });
  });

  it("offers nothing for a Replica checkpoint and the subtree entry only for a node with children", () => {
    const sub = CHECKPOINT_NODE_ACTIONS.find((a) => a.key === "delete_subtree")!;
    expect(sub.when!({ id: "a", name: "a", type: "standard", hasChildren: true })).toBe(true);
    expect(sub.when!({ id: "a", name: "a", type: "standard", hasChildren: false })).toBe(false);
    for (const a of CHECKPOINT_NODE_ACTIONS.filter((x) => x.when)) expect(a.when!({ id: "a", name: "a", type: "replica", hasChildren: true })).toBe(false);
  });
});

const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });
const SESSION = sessionView({ isSuperAdmin: false, permissions: ["hyperv.view", "hyperv.operate", "hyperv.destroy"] });
const VM = { id: "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf", name: "web 1", state: "running", checkpointType: "production" } as VmDetail;

function install(items: CheckpointRow[], now: string) {
  const runs: FakeRequest[] = [];
  installFakeApi({
    ...baseRoutes(SESSION),
    "POST /devices/:id/winmod-read/:action": () => ok({ action: "hyperv.checkpoint_list", takenAt: "2026-12-12T10:00:00Z", stale: false, refreshing: false, offline: false, data: { vmId: VM.id, checkpointType: "production", now, total: items.length, truncated: false, items } }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs.push(req);
      return ok({ jobId: "j", runId: "r1", action: req.params.action, status: "queued", expiresAt: "2026-12-12T11:00:00Z" });
    },
    "GET /winmod/runs/:id": () => ok({ runId: "r1", deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-12-12T10:00:00Z", ok: true, data: { opId: "o", jobId: null, state: "starting", revision: 1, epoch: 1, alreadyStarted: false } }),
  });
  return runs;
}

describe("the Checkpoints view", () => {
  it("draws the tree with Now under the checkpoint the VM runs on", async () => {
    install([cp("a", "first"), cp("b", "second", "a")], "b");
    renderWithProviders(<CheckpointsView device={HOST} vm={VM} />);
    expect(await screen.findByText("first")).toBeInTheDocument();
    expect(screen.getByText("second")).toBeInTheDocument();
    expect(screen.getByText("Now")).toBeInTheDocument();
    expect(screen.getByText(/Production checkpoints/)).toBeInTheDocument();
  });

  it("says what to do when there are none", async () => {
    install([], "");
    renderWithProviders(<CheckpointsView device={HOST} vm={VM} />);
    expect(await screen.findByText("No checkpoints yet")).toBeInTheDocument();
  });

  it("goes back to a checkpoint with the name typed, saving the current state by default, with a fresh opId", async () => {
    const runs = install([cp("a", "first")], "a");
    renderWithProviders(<CheckpointsView device={HOST} vm={VM} />);
    await userEvent.click(await screen.findByRole("button", { name: "Actions for first" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Go back to this checkpoint" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByRole("checkbox")).toBeChecked();
    expect(within(dialog).getByText(/It is running now/)).toBeInTheDocument();
    const go = within(dialog).getByRole("button", { name: "Go back" });
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox"), "first");
    await userEvent.click(go);
    await waitFor(() => expect(runs).toHaveLength(1));
    const body = runs[0]!.body as { params: Record<string, unknown>; confirm: string };
    expect(body.confirm).toBe("hyperv.checkpoint_apply:first");
    expect(body.params).toMatchObject({ vmId: VM.id, vmName: "web 1", checkpointId: "a", checkpointName: "first", saveCurrent: true });
    expect(String(body.params.opId)).toMatch(/^[0-9a-f-]{36}$/);
  });

  it("deletes a subtree and warns about a recovery checkpoint", async () => {
    const runs = install([cp("a", "backup", "", "recovery"), cp("b", "child", "a")], "b");
    renderWithProviders(<CheckpointsView device={HOST} vm={VM} />);
    await userEvent.click(await screen.findByRole("button", { name: "Actions for backup" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Delete with everything after it" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/a backup product made/)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByRole("textbox"), "backup");
    await userEvent.click(within(dialog).getByRole("button", { name: "Delete them" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect((runs[0]!.body as { params: Record<string, unknown> }).params).toMatchObject({ checkpointId: "a", subtree: true });
  });

  it("renames by ID with no confirmation", async () => {
    const runs = install([cp("a", "first")], "a");
    renderWithProviders(<CheckpointsView device={HOST} vm={VM} />);
    await userEvent.click(await screen.findByRole("button", { name: "Actions for first" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Rename" }));
    const dialog = await screen.findByRole("dialog");
    const box = within(dialog).getByRole("textbox");
    await userEvent.clear(box);
    await userEvent.type(box, "before upgrade");
    await userEvent.click(within(dialog).getByRole("button", { name: "Rename" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toEqual({ params: { vmId: VM.id, vmName: "web 1", checkpointId: "a", newName: "before upgrade" } });
  });

  it("creates a checkpoint with one click: the dialog runs it at once with a default name", async () => {
    const runs = install([], "");
    const Dialog = VM_ACTIONS.find((a) => a.key === "checkpoint_create")!.dialog;
    renderWithProviders(<Dialog device={HOST} vm={VM} onClose={() => {}} />);
    await waitFor(() => expect(runs).toHaveLength(1));
    const body = runs[0]!.body as { params: Record<string, unknown>; confirm?: string };
    expect(body.confirm).toBeUndefined();
    expect(String(body.params.name)).toMatch(/^EasyRMM \d{4}-\d\d-\d\d \d\d-\d\d$/);
    expect(await screen.findByText(/Hyper-V is working on it/)).toBeInTheDocument();
  });
});
