import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { ResizableNav, TreeNav, treeRows, type TreeNavItem } from "../../../../../components/TreeNav";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { categoryItems, policyItems, type PolicyDetail, type TreeNode } from "./admx";
import { PolicyEditor } from "./PolicyEditor";
import type { Gpo } from "./types";
import real from "./admxReal.fixture.json";

// The ADMX category browser: tolerant of bad or partial template data, and the same look and keys as a device's section column.
// admxReal.fixture.json is real data read from a DHI test domain controller (the full category tree, and one setting of each kind).

const TREE = real.tree as TreeNode[];
const DETAILS = real.details as unknown as PolicyDetail[];

function Harness({ items, start = "" }: { items: TreeNavItem[]; start?: string }) {
  const [active, setActive] = useState(start);
  return (
    <ResizableNav title="Categories" storeKey="test.admx.nav" aside={<TreeNav label="Template categories" allLabel="All settings" items={items} active={active} onChange={setActive} />}>
      <output data-testid="chosen">{active || "all"}</output>
    </ResizableNav>
  );
}

describe("the category tree reading odd data", () => {
  afterEach(() => {
    cleanup();
    window.localStorage.clear();
  });

  it("keeps every real category: orphans become top entries, none is lost, none is shown twice", () => {
    const items = categoryItems(TREE);
    expect(items.length).toBe(TREE.filter((n) => n.total > 0).length);
    const all = new Set(items.map((i) => i.id));
    const { rows } = treeRows(items, all);
    expect(rows.map((r) => r.item.id).sort()).toEqual([...all].sort());
    // The real tree has categories whose parent is not loaded; they stand at the top, with a note in their tooltip.
    const orphans = items.filter((i) => i.parent && !all.has(i.parent));
    expect(orphans.length).toBeGreaterThan(0);
    for (const o of orphans) {
      expect(rows.find((r) => r.item.id === o.id)?.depth).toBe(0);
      expect(o.title).toContain("parent category is not in the loaded templates");
    }
  });

  it("does not loop on a cycle, a self parent or a repeated id", () => {
    const items: TreeNavItem[] = [
      { id: "a", label: "A", parent: "b" },
      { id: "b", label: "B", parent: "a" },
      { id: "c", label: "C", parent: "c" },
      { id: "c", label: "C again", parent: null },
    ];
    const { rows } = treeRows(items, new Set(["a", "b", "c"]));
    expect(rows.map((r) => r.item.id).sort()).toEqual(["a", "b", "c"]);
  });

  it("shows a category with no name by its ID, and takes null, junk and missing fields without throwing", () => {
    const items = categoryItems([
      { id: "x:NONAME", display: "", parent: "", direct: 1, total: 1 },
      { id: "x:UNRESOLVED", display: "$(string.Missing)", parent: "", direct: 1, total: 2 },
      { id: "x:ZERO", display: "Empty", parent: "", direct: 0, total: 0 },
      null as unknown as TreeNode,
      { id: undefined, display: "x" } as unknown as TreeNode,
    ]);
    expect(items.map((i) => i.label)).toEqual(["x:NONAME", "x:UNRESOLVED"]);
    expect(items[0]!.note).toBe("no name");
    expect(categoryItems(null)).toEqual([]);
    expect(categoryItems({} as unknown as TreeNode[])).toEqual([]);
    expect(policyItems(null)).toEqual([]);
    expect(policyItems({ total: 0, items: null as unknown as [] })).toEqual([]);
  });

  it("renders the whole real tree and lets a category be chosen", async () => {
    render(<Harness items={categoryItems(TREE)} />);
    const tree = screen.getByRole("tree", { name: "Template categories" });
    const top = within(tree).getAllByRole("treeitem").filter((i) => i.getAttribute("aria-level") === "1");
    expect(top.length).toBeGreaterThan(2);
    await userEvent.click(tree.querySelector<HTMLElement>('[data-nav-id="Microsoft.Policies.Windows:ControlPanel"]')!);
    expect(screen.getByTestId("chosen")).toHaveTextContent("Microsoft.Policies.Windows:ControlPanel");
  });
});

describe("the category tree in the look and with the keys of the device section column", () => {
  afterEach(() => {
    cleanup();
    window.localStorage.clear();
  });
  const ITEMS: TreeNavItem[] = [
    { id: "r", label: "System", count: 3 },
    { id: "r1", label: "Windows Time", parent: "r", count: 1 },
    { id: "r2", label: "Logon", parent: "r", count: 2 },
    { id: "s", label: "Network", count: 1 },
  ];

  it("moves with Up, Down, Home and End, opens and closes a branch with Right and Left, and chooses with Enter", async () => {
    render(<Harness items={ITEMS} />);
    const tree = screen.getByRole("tree", { name: "Template categories" });
    expect(within(tree).getByRole("treeitem", { name: /All settings/ })).toHaveAttribute("aria-selected", "true");
    expect(within(tree).queryByRole("treeitem", { name: /Windows Time/ })).not.toBeInTheDocument();
    within(tree).getByRole("treeitem", { name: /All settings/ }).focus();
    await userEvent.keyboard("{ArrowDown}");
    await waitFor(() => expect(within(tree).getByRole("treeitem", { name: /System/ })).toHaveFocus());
    await userEvent.keyboard("{ArrowRight}");
    expect(within(tree).getByRole("treeitem", { name: /System/ })).toHaveAttribute("aria-expanded", "true");
    await userEvent.keyboard("{ArrowRight}");
    await waitFor(() => expect(within(tree).getByRole("treeitem", { name: /Windows Time/ })).toHaveFocus());
    await userEvent.keyboard("{ArrowLeft}");
    await waitFor(() => expect(within(tree).getByRole("treeitem", { name: /System/ })).toHaveFocus());
    await userEvent.keyboard("{ArrowLeft}");
    expect(within(tree).getByRole("treeitem", { name: /System/ })).toHaveAttribute("aria-expanded", "false");
    await userEvent.keyboard("{End}");
    await waitFor(() => expect(within(tree).getByRole("treeitem", { name: /Network/ })).toHaveFocus());
    await userEvent.keyboard("{Enter}");
    expect(screen.getByTestId("chosen")).toHaveTextContent("s");
    await userEvent.keyboard("{Home}");
    await waitFor(() => expect(within(tree).getByRole("treeitem", { name: /All settings/ })).toHaveFocus());
  });

  it("opens the path to a category that is chosen from outside", () => {
    render(<Harness items={ITEMS} start="r2" />);
    const tree = screen.getByRole("tree", { name: "Template categories" });
    expect(within(tree).getByRole("treeitem", { name: /Logon/ })).toHaveAttribute("aria-selected", "true");
  });

  it("uses the same row classes as VerticalTabs for the active and the other rows", () => {
    render(<Harness items={ITEMS} />);
    const tree = screen.getByRole("tree", { name: "Template categories" });
    expect(within(tree).getByRole("treeitem", { name: /All settings/ }).className).toContain("bg-accent-soft font-medium text-fg");
    expect(within(tree).getByRole("treeitem", { name: /Network/ }).className).toContain("text-muted hover:bg-hover hover:text-fg");
  });

  it("is resized with its handle, the width is kept, and Enter or a double click goes back to the device column's width", async () => {
    const { unmount } = render(<Harness items={ITEMS} />);
    const handle = screen.getByRole("separator", { name: "Resize categories" });
    expect(handle).toHaveAttribute("aria-valuenow", "208");
    handle.focus();
    await userEvent.keyboard("{ArrowRight}{ArrowRight}");
    expect(handle).toHaveAttribute("aria-valuenow", "240");
    await userEvent.keyboard("{Home}");
    expect(handle).toHaveAttribute("aria-valuenow", "160");
    await userEvent.keyboard("{End}");
    expect(handle).toHaveAttribute("aria-valuenow", "480");
    unmount();
    render(<Harness items={ITEMS} />);
    const again = screen.getByRole("separator", { name: "Resize categories" });
    expect(again).toHaveAttribute("aria-valuenow", "480");
    // Never wider than 45% of the space it is in, so the main sidebar cannot squeeze the content out.
    expect(again.closest("[style]")!.className).toContain("min(var(--nav-w),45%)");
    await userEvent.dblClick(again);
    expect(again).toHaveAttribute("aria-valuenow", "208");
  });
});

describe("the category tree's right-click menu", () => {
  afterEach(() => {
    cleanup();
    window.localStorage.clear();
  });
  const ITEMS: TreeNavItem[] = [
    { id: "r", label: "System", count: 3 },
    { id: "r1", label: "Windows Time", parent: "r", count: 1 },
    { id: "s", label: "Network", count: 1 },
  ];
  const names = () => screen.getAllByRole("menuitem").map((m) => m.textContent);

  it("opens on right-click with Open, Expand, Expand all below, Collapse all and Copy category path, and acts", async () => {
    render(<Harness items={ITEMS} />);
    const tree = screen.getByRole("tree");
    fireEvent.contextMenu(within(tree).getByRole("treeitem", { name: /System/ }));
    expect(names()).toEqual(["Open", "Expand", "Expand all below", "Collapse all", "Copy category path"]);
    await userEvent.click(screen.getByRole("menuitem", { name: "Expand all below" }));
    expect(within(tree).getByRole("treeitem", { name: /Windows Time/ })).toBeInTheDocument();
    fireEvent.contextMenu(within(tree).getByRole("treeitem", { name: /Windows Time/ }));
    expect(names()).toEqual(["Open", "Collapse all", "Copy category path"]);
    await userEvent.click(screen.getByRole("menuitem", { name: "Open" }));
    expect(screen.getByTestId("chosen")).toHaveTextContent("r1");
    fireEvent.contextMenu(within(tree).getByRole("treeitem", { name: /Windows Time/ }));
    await userEvent.click(screen.getByRole("menuitem", { name: "Collapse all" }));
    expect(within(tree).queryByRole("treeitem", { name: /Windows Time/ })).not.toBeInTheDocument();
  });

  it("opens from the keyboard (Shift+F10, the context-menu key), returns focus on Escape, and from the ... button", async () => {
    render(<Harness items={ITEMS} />);
    const tree = screen.getByRole("tree");
    const row = within(tree).getByRole("treeitem", { name: /Network/ });
    row.focus();
    await userEvent.keyboard("{Shift>}{F10}{/Shift}");
    expect(screen.getByRole("menu", { name: "Network" })).toBeInTheDocument();
    await userEvent.keyboard("{Escape}");
    expect(screen.queryByRole("menu")).not.toBeInTheDocument();
    await waitFor(() => expect(row).toHaveFocus());
    await userEvent.keyboard("{ContextMenu}");
    expect(screen.getByRole("menu", { name: "Network" })).toBeInTheDocument();
    await userEvent.keyboard("{Escape}");
    await userEvent.click(within(tree).getByRole("button", { name: "Menu for Network" }));
    expect(screen.getByRole("menu", { name: "Network" })).toBeInTheDocument();
  });

  it("copies the category path", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true });
    render(<Harness items={ITEMS} start="r1" />);
    fireEvent.contextMenu(within(screen.getByRole("tree")).getByRole("treeitem", { name: /Windows Time/ }));
    await userEvent.click(screen.getByRole("menuitem", { name: "Copy category path" }));
    expect(writeText).toHaveBeenCalledWith("System > Windows Time");
  });
});

describe("the category tree's filter and states", () => {
  afterEach(() => {
    cleanup();
    window.localStorage.clear();
  });
  const ITEMS: TreeNavItem[] = [
    { id: "r", label: "System", count: 3 },
    { id: "r1", label: "Windows Time", parent: "r", count: 1 },
    { id: "s", label: "Network", count: 1 },
  ];

  it("keeps matches and the parents above them, opened, with the match marked; clearing it restores the tree", async () => {
    render(<Harness items={ITEMS} />);
    const tree = screen.getByRole("tree");
    await userEvent.type(screen.getByRole("searchbox", { name: /Filter/ }), "time");
    expect(within(tree).getByRole("treeitem", { name: /System/ })).toHaveAttribute("aria-expanded", "true");
    const hit = within(tree).getByRole("treeitem", { name: /Windows Time/ });
    expect(hit.querySelector("mark")).toHaveTextContent("Time");
    expect(within(tree).queryByRole("treeitem", { name: /Network/ })).not.toBeInTheDocument();
    await userEvent.clear(screen.getByRole("searchbox", { name: /Filter/ }));
    expect(within(tree).getByRole("treeitem", { name: /Network/ })).toBeInTheDocument();
    expect(within(tree).queryByRole("treeitem", { name: /Windows Time/ })).not.toBeInTheDocument();
  });

  it("says so when nothing matches, when there are no categories, and shows a skeleton while loading", async () => {
    const { unmount } = render(<Harness items={ITEMS} />);
    await userEvent.type(screen.getByRole("searchbox", { name: /Filter/ }), "zzz");
    expect(screen.getByText(/No category matches/)).toBeInTheDocument();
    unmount();
    render(<Harness items={[]} />);
    expect(screen.getByText("No categories in the loaded templates.")).toBeInTheDocument();
    cleanup();
    render(<ResizableNav title="Categories" storeKey="t" aside={<TreeNav label="Template categories" allLabel="All" items={[]} active="" onChange={() => {}} loading />}>x</ResizableNav>);
    expect(screen.getByRole("status", { name: "Loading categories" })).toBeInTheDocument();
    expect(screen.queryByText(/No categories/)).not.toBeInTheDocument();
  });
});

describe("a setting read from real template data", () => {
  afterEach(cleanup);
  const GPO = { id: "11111111-1111-1111-1111-111111111111", name: "Baseline", computer: { directory: 1, sysvol: 1 }, user: { directory: 0, sysvol: 0 }, default: false } as unknown as Gpo;

  it("opens every kind of real setting (each element type, no path) without the error boundary", async () => {
    const byId = new Map(DETAILS.map((d) => [d.policy.id, d]));
    installFakeApi({ ...baseRoutes(sessionView({ permissions: ["device.view"] })), "GET /devices/:id/gpo/admx/policy": (req) => ok(byId.get(req.query.get("id") ?? "")) });
    const dev = device("d1", "DC1", { platform: "windows" });
    for (const d of DETAILS) {
      const { unmount } = renderWithProviders(<PolicyEditor device={dev} gpo={GPO} policyId={d.policy.id} defaultScope="computer" canEdit onClose={() => {}} />);
      expect(await screen.findByRole("dialog", { name: d.policy.display || d.policy.id })).toBeInTheDocument();
      unmount();
    }
    expect(DETAILS.length).toBeGreaterThan(10);
  });

  it("shows a setting that has no name by its ID, and one with an unknown element type, a nameless choice and no explanation", async () => {
    const odd = {
      policy: {
        id: "x:Odd", name: "Odd", class: "Machine", display: "", category: "x:Gone", key: "Software\\Policies\\Odd",
        elements: [
          { id: "E1", type: "mystery" },
          { id: "E2", type: "enum", items: [{ display: "", value: { type: "DWord", num: 1 } }] },
          { id: "E3", type: "enum", items: null },
        ],
      },
      path: "",
    };
    installFakeApi({ ...baseRoutes(sessionView({ permissions: ["device.view"] })), "GET /devices/:id/gpo/admx/policy": ok(odd) });
    renderWithProviders(<PolicyEditor device={device("d1", "DC1", { platform: "windows" })} gpo={GPO} policyId="x:Odd" defaultScope="computer" canEdit onClose={() => {}} />);
    const dlg = await screen.findByRole("dialog", { name: "x:Odd" });
    await userEvent.click(within(dlg).getByRole("radio", { name: "Enabled" }));
    expect(within(dlg).getByRole("option", { name: "Choice 1" })).toBeInTheDocument();
  });
});
