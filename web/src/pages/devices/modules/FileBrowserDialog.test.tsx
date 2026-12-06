import { describe, expect, it, vi } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../test/fakeApi";
import { device } from "../../../test/fixtures";
import { renderWithProviders } from "../../../test/render";
import { FileBrowserDialog, type BrowseData } from "./FileBrowserDialog";

// The console's one folder browser (Hyper-V's host browser and the share form's folder picker use it).

const EMPTY: BrowseData = { path: "", parent: "", volumes: [], defaults: [], items: [], truncated: false };
const folder = (path: string) => ({ name: path.split("\\").pop()!, path, kind: "folder" as const });
const isoFile = (path: string, size = 1e6) => ({ name: path.split("\\").pop()!, path, kind: "file" as const, sizeBytes: size });

const DISKS: BrowseData = {
  ...EMPTY,
  volumes: [{ path: "C:\\", label: "Windows", freeBytes: 1e11, sizeBytes: 1.6e11 }, { path: "D:\\", label: "", freeBytes: 5e11, sizeBytes: 1e12 }],
  defaults: [{ label: "Virtual machines", path: "D:\\VMs" }],
};
const TREE: Record<string, BrowseData> = {
  "": DISKS,
  "C:\\": { ...EMPTY, path: "C:\\", items: [folder("C:\\Shares"), folder("C:\\Users")] },
  "C:\\Shares": { ...EMPTY, path: "C:\\Shares", parent: "C:\\", items: [folder("C:\\Shares\\Data"), isoFile("C:\\Shares\\setup.iso"), isoFile("C:\\Shares\\notes.txt")] },
  "C:\\Shares\\Data": { ...EMPTY, path: "C:\\Shares\\Data", parent: "C:\\Shares" },
  "C:\\Users": { ...EMPTY, path: "C:\\Users", parent: "C:\\" },
  "D:\\VMs": { ...EMPTY, path: "D:\\VMs", parent: "D:\\", items: [isoFile("D:\\VMs\\disk.vhdx")] },
};

function setup() {
  const runs = new Map<string, unknown>();
  const api = installFakeApi({
    ...baseRoutes(sessionView()),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      const path = ((req.body as { params?: { path?: string } }).params?.path) ?? "";
      const id = `run${runs.size}`;
      runs.set(id, TREE[path] ?? null);
      return ok({ jobId: "j", runId: id, action: req.params.action, status: "queued", expiresAt: "2026-12-05T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) => {
      const data = runs.get(req.params.id!);
      return ok(data
        ? { runId: req.params.id, deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: true, data }
        : { runId: req.params.id, deviceId: "d1", action: "x", version: 1, status: "failed", finishedAt: "2026-12-05T10:00:00Z", ok: false, failure: { code: "path_not_found", message: "That folder does not exist on this computer." } });
    },
  });
  return api;
}
const reads = (api: ReturnType<typeof installFakeApi>) => api.callsTo("POST /devices/:id/winmod/:action").map((c) => (c.body as { params: { path?: string } }).params.path ?? "");

function show(props: Partial<Parameters<typeof FileBrowserDialog>[0]> = {}) {
  const onPick = vi.fn();
  const onClose = vi.fn();
  renderWithProviders(<FileBrowserDialog device={device("d1", "FS1")} action="file_shares.folder_browse" title="Choose a folder" mode="folder" onPick={onPick} onClose={onClose} {...props} />);
  return { onPick, onClose };
}
const item = (name: string | RegExp) => screen.findByRole("treeitem", { name });

describe("the folder browser", () => {
  it("starts at the computer with its disks, and reads a folder only when it is opened", async () => {
    const api = setup();
    show();
    expect(await item("Windows (C:)")).toBeInTheDocument();
    expect(screen.getByRole("treeitem", { name: "FS1" })).toHaveAttribute("aria-expanded", "true");
    expect(screen.getByRole("treeitem", { name: "D:" })).toBeInTheDocument();
    expect(screen.getByRole("treeitem", { name: /Virtual machines/ })).toBeInTheDocument();
    expect(reads(api)).toEqual([""]);
    // Opening C: reads it and shows its folders under it.
    await userEvent.click((await item("Windows (C:)")).firstElementChild!);
    expect(await item("Shares")).toHaveAttribute("aria-level", "3");
    expect(reads(api)).toEqual(["", "C:\\"]);
    expect(screen.getByRole("treeitem", { name: "Windows (C:)" })).toHaveAttribute("aria-expanded", "true");
  });

  it("chooses the highlighted folder with OK and shows its path", async () => {
    setup();
    const { onPick } = show();
    await userEvent.dblClick(await item("Windows (C:)"));
    await userEvent.click(await item("Shares"));
    expect(screen.getByRole("treeitem", { name: "Shares" })).toHaveAttribute("aria-selected", "true");
    expect(screen.getByLabelText("Chosen path")).toHaveTextContent("C:\\Shares");
    await userEvent.click(screen.getByRole("button", { name: "OK" }));
    expect(onPick).toHaveBeenCalledWith("C:\\Shares");
  });

  it("drops the arrow of a folder that turns out to have no sub-folders, and cancels", async () => {
    setup();
    const { onPick, onClose } = show();
    await userEvent.dblClick(await item("Windows (C:)"));
    await userEvent.dblClick(await item("Users"));
    await waitFor(() => expect(screen.getByRole("treeitem", { name: "Users" })).not.toHaveAttribute("aria-expanded"));
    await userEvent.click(screen.getByRole("button", { name: "Cancel" }));
    expect(onClose).toHaveBeenCalled();
    expect(onPick).not.toHaveBeenCalled();
  });

  it("moves, opens and picks with the keyboard", async () => {
    const api = setup();
    const { onPick } = show();
    await item("Windows (C:)");
    const tree = screen.getByRole("tree");
    tree.focus();
    await userEvent.keyboard("{ArrowDown}");
    expect(screen.getByRole("treeitem", { name: "Windows (C:)" })).toHaveAttribute("aria-selected", "true");
    await userEvent.keyboard("{ArrowRight}");
    expect(await item("Shares")).toBeInTheDocument();
    expect(reads(api)).toEqual(["", "C:\\"]);
    await userEvent.keyboard("{ArrowRight}");
    expect(screen.getByRole("treeitem", { name: "Shares" })).toHaveAttribute("aria-selected", "true");
    await userEvent.keyboard("{ArrowRight}");
    expect(await item("Data")).toBeInTheDocument();
    await userEvent.keyboard("{ArrowLeft}");
    await waitFor(() => expect(screen.queryByRole("treeitem", { name: "Data" })).toBeNull());
    await userEvent.keyboard("{ArrowLeft}");
    expect(screen.getByRole("treeitem", { name: "Windows (C:)" })).toHaveAttribute("aria-selected", "true");
    await userEvent.keyboard("{End}");
    expect(screen.getByRole("treeitem", { name: /Virtual machines/ })).toHaveAttribute("aria-selected", "true");
    await userEvent.keyboard("{Home}{ArrowDown}{ArrowDown}{Enter}");
    expect(screen.getByRole("treeitem", { name: "Shares" })).toHaveAttribute("aria-selected", "true");
    expect(onPick).toHaveBeenCalledWith("C:\\Shares");
  });

  it("opens a node with Enter when the pick is refused, and never picks it", async () => {
    setup();
    const { onPick } = show({ refuse: (p) => (/^[A-Z]:\\$/.test(p) ? "A drive root cannot be shared." : null) });
    await userEvent.click(await item("Windows (C:)"));
    expect(screen.getByText("A drive root cannot be shared.")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "OK" })).toBeDisabled();
    await userEvent.keyboard("{Enter}");
    expect(await item("Shares")).toBeInTheDocument();
    expect(onPick).not.toHaveBeenCalled();
    await userEvent.click(screen.getByRole("treeitem", { name: "Shares" }));
    expect(screen.getByRole("button", { name: "OK" })).toBeEnabled();
  });

  it("says why a folder could not be read, and picks nothing from it", async () => {
    setup();
    show();
    await userEvent.dblClick(await item("D:"));
    expect(await screen.findByText("That folder does not exist on this computer.")).toBeInTheDocument();
    await userEvent.click(screen.getByRole("treeitem", { name: "FS1" }));
    expect(screen.getByRole("button", { name: "OK" })).toBeDisabled();
  });
});

describe("the folder browser in file mode (Hyper-V)", () => {
  it("lists only the files of the wanted kind beside the folder tree and picks one", async () => {
    setup();
    const { onPick } = show({ action: "hyperv.host_browse", mode: "file", extensions: [".iso", ".vhdx"], title: "Choose an image" });
    expect(await screen.findByText("Pick a folder to see its files.")).toBeInTheDocument();
    await userEvent.dblClick(await item("Windows (C:)"));
    await userEvent.click(await item("Shares"));
    const files = await screen.findByRole("list", { name: "Files in the folder" });
    expect(await within(files).findByText("setup.iso")).toBeInTheDocument();
    expect(within(files).queryByText("notes.txt")).toBeNull();
    // A folder is no pick in this mode: OK waits for a file.
    expect(screen.getByRole("button", { name: "OK" })).toBeDisabled();
    await userEvent.click(within(files).getByRole("button", { name: /setup\.iso/ }));
    expect(screen.getByLabelText("Chosen path")).toHaveTextContent("C:\\Shares\\setup.iso");
    await userEvent.click(screen.getByRole("button", { name: "OK" }));
    expect(onPick).toHaveBeenCalledWith("C:\\Shares\\setup.iso");
  });

  it("reads a default folder from its shortcut", async () => {
    const api = setup();
    const { onPick } = show({ action: "hyperv.host_browse", mode: "file", extensions: [".vhdx"] });
    await userEvent.click(await item(/Virtual machines/));
    const files = await screen.findByRole("list", { name: "Files in the folder" });
    await userEvent.dblClick(await within(files).findByRole("button", { name: /disk\.vhdx/ }));
    expect(onPick).toHaveBeenCalledWith("D:\\VMs\\disk.vhdx");
    expect(reads(api)).toEqual(["", "D:\\VMs"]);
  });
});
