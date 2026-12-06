import { ChevronRight, ChevronsDownUp, ChevronsUpDown, Copy, FolderOpen, MoreHorizontal, Folder } from "lucide-react";
import { useEffect, useMemo, useRef, useState, type KeyboardEvent, type PointerEvent, type ReactNode } from "react";
import { RowMenu, type RowMenuItem } from "../nav/RowMenu";
import { cx, Input, Skeleton } from "./ui";

/** One entry of a navigation tree. A missing or unknown parent makes it a top entry; nothing here throws on odd input. */
export interface TreeNavItem {
  id: string;
  label: string;
  parent?: string | null;
  /** A small count shown at the end of the row. */
  count?: number;
  /** A short note shown after the label when the entry is odd (no name, parent missing). */
  note?: string;
  /** The longer explanation for the note, shown as the row's tooltip. */
  title?: string;
}

export interface TreeRow {
  item: TreeNavItem;
  depth: number;
  hasChildren: boolean;
}

/** Orders items parents-before-children whatever their order in, puts orphans and cycle members at the top, and drops duplicates. */
export function treeRows(items: TreeNavItem[], expanded: ReadonlySet<string>): { rows: TreeRow[]; parentOf: Map<string, string> } {
  const byId = new Map<string, TreeNavItem>();
  for (const it of items) if (it && typeof it.id === "string" && it.id !== "" && !byId.has(it.id)) byId.set(it.id, it);
  const kids = new Map<string, TreeNavItem[]>();
  const tops: TreeNavItem[] = [];
  for (const it of byId.values()) {
    const p = it.parent;
    if (p && p !== it.id && byId.has(p)) kids.set(p, [...(kids.get(p) ?? []), it]);
    else tops.push(it);
  }
  const rows: TreeRow[] = [];
  const parentOf = new Map<string, string>();
  const seen = new Set<string>();
  const walk = (it: TreeNavItem, depth: number) => {
    if (seen.has(it.id)) return;
    seen.add(it.id);
    const ch = kids.get(it.id) ?? [];
    rows.push({ item: it, depth, hasChildren: ch.length > 0 });
    if (!expanded.has(it.id)) {
      // Still index the hidden descendants' parents so a selection inside can be revealed.
      const index = (n: TreeNavItem) => {
        for (const c of kids.get(n.id) ?? []) {
          if (parentOf.has(c.id) || seen.has(c.id)) continue;
          seen.add(c.id);
          parentOf.set(c.id, n.id);
          index(c);
        }
      };
      index(it);
      return;
    }
    for (const c of ch) {
      parentOf.set(c.id, it.id);
      walk(c, depth + 1);
    }
  };
  for (const t of tops) walk(t, 0);
  // Entries only reachable through a cycle: show them as top entries rather than lose them.
  for (const it of byId.values()) if (!seen.has(it.id)) walk(it, 0);
  return { rows, parentOf };
}

/** The ids above an item, nearest first, for opening the path to it. */
function ancestorsOf(id: string, items: TreeNavItem[]): string[] {
  const parent = new Map(items.map((i) => [i.id, i.parent ?? ""]));
  const out: string[] = [];
  let at = parent.get(id) ?? "";
  while (at && parent.has(at) && !out.includes(at) && at !== id) {
    out.push(at);
    at = parent.get(at) ?? "";
  }
  return out;
}

export const NAV_MIN = 160;
export const NAV_MAX = 480;
export const NAV_DEFAULT = 208; // the width of a device's section column (w-52)

export function clampNav(w: number): number {
  return Math.min(NAV_MAX, Math.max(NAV_MIN, Math.round(w)));
}

function readWidth(key: string): number {
  try {
    const v = Number(window.localStorage.getItem(key));
    return v > 0 ? clampNav(v) : NAV_DEFAULT;
  } catch {
    return NAV_DEFAULT;
  }
}

/**
 * A navigation tree that looks and behaves like a device's section column (VerticalTabs): the same rows, active colour, Up/Down/
 * Home/End keys, with Left/Right to close and open a branch. The first entry, "All", selects nothing (id ""). The pane can be
 * dragged wider or narrower (or with the arrow keys on its handle) and double-click resets it. Put it in a `ResizableNav`.
 */
/** A label with the part that matches the filter marked. */
function Marked({ text, q }: { text: string; q: string }) {
  const at = q ? text.toLowerCase().indexOf(q.toLowerCase()) : -1;
  if (at < 0) return <>{text}</>;
  return (
    <>
      {text.slice(0, at)}
      <mark className="rounded-sm bg-accent-soft px-0.5 text-fg">{text.slice(at, at + q.length)}</mark>
      {text.slice(at + q.length)}
    </>
  );
}

export function TreeNav({ items, active, onChange, label, allLabel, className, loading = false }: {
  items: TreeNavItem[];
  active: string;
  onChange: (id: string) => void;
  label: string;
  allLabel: string;
  className?: string;
  /** The entries are still being read: a skeleton stands in. */
  loading?: boolean;
}) {
  const [filter, setFilter] = useState("");
  const q = filter.trim();
  const [expanded, setExpanded] = useState<Set<string>>(() => new Set(ancestorsOf(active, items)));
  const [focusId, setFocusId] = useState<string | null>(null);
  const root = useRef<HTMLDivElement>(null);
  const [menu, setMenu] = useState<{ anchor: HTMLElement; id: string } | null>(null);
  // A chosen category opens the path to it (a link or a search result may choose one that is closed).
  useEffect(() => {
    if (!active) return;
    const up = ancestorsOf(active, items);
    setExpanded((cur) => (up.every((a) => cur.has(a)) ? cur : new Set([...cur, ...up])));
  }, [active, items]);
  // A filter keeps the entries that match and the parents above them, all opened.
  const shown = useMemo(() => {
    if (!q) return items;
    const keep = new Set<string>();
    for (const i of items) if (i.label.toLowerCase().includes(q.toLowerCase())) {
      keep.add(i.id);
      for (const a of ancestorsOf(i.id, items)) keep.add(a);
    }
    return items.filter((i) => keep.has(i.id));
  }, [items, q]);
  const openSet = useMemo(() => (q ? new Set(shown.map((i) => i.id)) : expanded), [shown, expanded, q]);
  const { rows, parentOf } = useMemo(() => treeRows(shown, openSet), [shown, openSet]);
  const all: TreeRow[] = [{ item: { id: "", label: allLabel }, depth: 0, hasChildren: false }, ...rows];
  const current = focusId !== null && all.some((r) => r.item.id === focusId) ? focusId : all.some((r) => r.item.id === active) ? active : "";

  const focusRow = (id: string) => {
    setFocusId(id);
    requestAnimationFrame(() => root.current?.querySelector<HTMLElement>(`[data-nav-id="${CSS.escape(id)}"]`)?.focus());
  };
  const toggle = (id: string, open: boolean) =>
    setExpanded((cur) => {
      const next = new Set(cur);
      if (open) next.add(id);
      else next.delete(id);
      return next;
    });

  const label0 = (id: string) => items.find((i) => i.id === id)?.label ?? id;
  /** Every id below an item. */
  const below = (id: string): string[] => {
    const out: string[] = [];
    const walk = (p: string) => {
      for (const i of items) if (i.parent === p && i.id !== p && !out.includes(i.id)) {
        out.push(i.id);
        walk(i.id);
      }
    };
    walk(id);
    return out;
  };
  const pathOf = (id: string) => [...ancestorsOf(id, items).reverse(), id].map(label0).join(" > ");
  const menuItems = (row: TreeRow): RowMenuItem[] => {
    const id = row.item.id;
    if (id === "") return [
      { key: "open", label: "Open", icon: <FolderOpen className="size-4" aria-hidden />, onSelect: () => onChange("") },
      { key: "collapseAll", label: "Collapse all", icon: <ChevronsDownUp className="size-4" aria-hidden />, onSelect: () => setExpanded(new Set()) },
    ];
    const open = openSet.has(id);
    const out: RowMenuItem[] = [{ key: "open", label: "Open", icon: <FolderOpen className="size-4" aria-hidden />, onSelect: () => onChange(id) }];
    if (row.hasChildren) {
      out.push({ key: "toggle", label: open ? "Collapse" : "Expand", icon: <Folder className="size-4" aria-hidden />, onSelect: () => toggle(id, !open) });
      out.push({ key: "expandBelow", label: "Expand all below", icon: <ChevronsUpDown className="size-4" aria-hidden />, onSelect: () => setExpanded((c) => new Set([...c, id, ...below(id)])) });
    }
    out.push({ key: "collapseAll", label: "Collapse all", icon: <ChevronsDownUp className="size-4" aria-hidden />, onSelect: () => setExpanded(new Set()) });
    out.push({ key: "copy", label: "Copy category path", icon: <Copy className="size-4" aria-hidden />, onSelect: () => void navigator.clipboard?.writeText(pathOf(id)) });
    return out;
  };

  function onKey(e: KeyboardEvent<HTMLDivElement>, row: TreeRow, index: number) {
    if (e.key === "ContextMenu" || (e.key === "F10" && e.shiftKey)) {
      e.preventDefault();
      setMenu({ anchor: e.currentTarget, id: row.item.id });
      return;
    }
    const go = (i: number) => {
      const r = all[Math.max(0, Math.min(all.length - 1, i))];
      if (r) focusRow(r.item.id);
    };
    switch (e.key) {
      case "ArrowDown": e.preventDefault(); go(index + 1); break;
      case "ArrowUp": e.preventDefault(); go(index - 1); break;
      case "Home": e.preventDefault(); go(0); break;
      case "End": e.preventDefault(); go(all.length - 1); break;
      case "ArrowRight":
        e.preventDefault();
        if (row.hasChildren && !openSet.has(row.item.id)) toggle(row.item.id, true);
        else if (row.hasChildren) go(index + 1);
        break;
      case "ArrowLeft": {
        e.preventDefault();
        if (row.hasChildren && openSet.has(row.item.id)) toggle(row.item.id, false);
        else {
          const p = parentOf.get(row.item.id);
          if (p) focusRow(p);
        }
        break;
      }
      case "Enter":
      case " ":
        e.preventDefault();
        onChange(row.item.id);
        break;
    }
  }

  return (
    <>
    <div className="sticky -top-2 z-10 -mx-2 -mt-2 mb-1 bg-surface px-2 pt-2 pb-1.5">
      <Input type="search" aria-label={`Filter ${label.toLowerCase()}`} placeholder="Filter categories" value={filter} onChange={(e) => setFilter(e.target.value)} className="w-full" />
    </div>
    {loading ? (
      <div className="flex flex-col gap-1.5 px-1 py-1" role="status" aria-label="Loading categories">
        {["w-9/12", "w-7/12", "w-10/12", "w-8/12", "w-9/12"].map((w, i) => <Skeleton key={i} className={`h-6 ${w}`} />)}
      </div>
    ) : q && rows.length === 0 ? (
      <p className="px-2 py-3 text-sm text-muted">No category matches “{q}”.</p>
    ) : items.length === 0 ? (
      <p className="px-2 py-3 text-sm text-muted">No categories in the loaded templates.</p>
    ) : null}
    <div ref={root} role="tree" aria-label={label} className={cx("flex flex-col gap-0.5", className, loading && "hidden")}>
      {all.map((row, index) => {
        const id = row.item.id;
        const selected = id === active;
        const open = openSet.has(id);
        return (
          <div
            key={id || "all"}
            role="treeitem"
            aria-level={row.depth + 1}
            aria-selected={selected}
            aria-expanded={row.hasChildren ? open : undefined}
            data-nav-id={id}
            tabIndex={id === current ? 0 : -1}
            title={row.item.title ?? row.item.label}
            onFocus={() => setFocusId(id)}
            onClick={() => onChange(id)}
            onKeyDown={(e) => onKey(e, row, index)}
            aria-haspopup="menu"
            onContextMenu={(e) => {
              e.preventDefault();
              setMenu({ anchor: e.currentTarget, id });
            }}
            style={{ paddingLeft: `${0.5 + row.depth * 0.75}rem` }}
            className={cx(
              "group/row flex w-full cursor-pointer items-center gap-1 rounded-md py-1.5 pr-3 text-left text-sm transition-colors motion-reduce:transition-none outline-none focus-visible:ring-2 focus-visible:ring-accent",
              selected ? "bg-accent-soft font-medium text-fg" : "text-muted hover:bg-hover hover:text-fg",
            )}
          >
            <span
              aria-hidden
              className={cx("flex size-4 shrink-0 items-center justify-center", !row.hasChildren && "invisible")}
              onClick={(e) => {
                e.stopPropagation();
                toggle(id, !open);
              }}
            >
              <ChevronRight className={cx("size-3.5 transition-transform motion-reduce:transition-none", open && "rotate-90")} />
            </span>
            <span className="min-w-0 flex-1 truncate"><Marked text={row.item.label} q={id === "" ? "" : q} /></span>
            {row.item.note && <span className="shrink-0 text-xs font-normal text-subtle">{row.item.note}</span>}
            <button
              type="button"
              tabIndex={-1}
              aria-label={`Menu for ${row.item.label}`}
              className="invisible shrink-0 rounded p-0.5 text-muted hover:bg-hover group-hover/row:visible group-focus-within/row:visible"
              onClick={(e) => {
                e.stopPropagation();
                setMenu({ anchor: e.currentTarget.closest<HTMLElement>('[role="treeitem"]') ?? e.currentTarget, id });
              }}
            >
              <MoreHorizontal className="size-4" aria-hidden />
            </button>
            {row.item.count !== undefined && <span className="shrink-0 text-xs font-normal text-muted tabular-nums">{row.item.count}</span>}
          </div>
        );
      })}
      {menu && (
        <RowMenu
          anchor={menu.anchor}
          label={label0(menu.id) || allLabel}
          items={menuItems(all.find((r) => r.item.id === menu.id) ?? all[0]!)}
          onClose={(back) => {
            const id = menu.id;
            setMenu(null);
            if (back) focusRow(id);
          }}
        />
      )}
    </div>
    </>
  );
}

/**
 * The pane around a TreeNav, or any column of a page: a bordered column of the device section column's look, a header in the
 * same place, and a drag handle on its right edge. The width is kept per `storeKey`. Beside the content it is a column from the
 * large breakpoint up and never takes more than 45% of the space it is in, so the resizable main sidebar cannot squeeze the
 * content out; below that it stacks over the content and scrolls. `tall` lets the column grow with the window (an editor that fills it).
 */
export function ResizableNav({ title, storeKey, children, aside, tall = false }: { title: string; storeKey: string; children: ReactNode; aside: ReactNode; tall?: boolean }) {
  const [width, setWidth] = useState<number>(() => readWidth(storeKey));
  const [dragging, setDragging] = useState(false);
  const box = useRef<HTMLDivElement>(null);
  const save = (w: number) => {
    setWidth(w);
    try {
      window.localStorage.setItem(storeKey, String(w));
    } catch {
      /* the width is a convenience */
    }
  };
  const reset = () => {
    setWidth(NAV_DEFAULT);
    try {
      window.localStorage.removeItem(storeKey);
    } catch {
      /* ignore */
    }
  };
  function move(e: PointerEvent<HTMLDivElement>) {
    if (!dragging || !box.current) return;
    setWidth(clampNav(e.clientX - box.current.getBoundingClientRect().left));
  }
  function key(e: KeyboardEvent<HTMLDivElement>) {
    const step = e.shiftKey ? 48 : 16;
    if (e.key === "ArrowLeft") save(clampNav(width - step));
    else if (e.key === "ArrowRight") save(clampNav(width + step));
    else if (e.key === "Home") save(NAV_MIN);
    else if (e.key === "End") save(NAV_MAX);
    else if (e.key === "Enter") reset();
    else return;
    e.preventDefault();
  }
  return (
    <div ref={box} className="grid grid-cols-1 gap-3 lg:grid-cols-[min(var(--nav-w),45%)_minmax(0,1fr)] lg:gap-4" style={{ ["--nav-w" as string]: `${width}px` }}>
      <div className="relative min-w-0">
        <div className={cx("flex max-h-72 min-w-0 flex-col overflow-hidden rounded-md border border-line bg-surface", tall ? "lg:max-h-[max(34rem,calc(100vh-13rem))]" : "lg:max-h-[34rem]")}>
          <div className="flex h-10 shrink-0 items-center border-b border-line px-4 text-sm font-semibold">{title}</div>
          <div className="min-h-0 flex-1 overflow-y-auto p-2">{aside}</div>
        </div>
        <div
          role="separator"
          aria-orientation="vertical"
          aria-label={`Resize ${title.toLowerCase()}`}
          aria-valuenow={width}
          aria-valuemin={NAV_MIN}
          aria-valuemax={NAV_MAX}
          tabIndex={0}
          title="Drag to resize. Double-click to reset."
          onPointerDown={(e) => {
            if (e.button !== 0) return;
            e.currentTarget.setPointerCapture?.(e.pointerId);
            setDragging(true);
          }}
          onPointerMove={move}
          onPointerUp={(e) => {
            if (!dragging) return;
            if (e.currentTarget.hasPointerCapture?.(e.pointerId)) e.currentTarget.releasePointerCapture(e.pointerId);
            setDragging(false);
            save(width);
          }}
          onPointerCancel={() => setDragging(false)}
          onDoubleClick={reset}
          onKeyDown={key}
          className="group absolute inset-y-0 -right-2.5 z-10 hidden w-2 cursor-col-resize touch-none select-none lg:block"
        >
          <span aria-hidden className={cx("absolute inset-y-0 left-1/2 w-0.5 -translate-x-1/2 transition-colors", dragging ? "bg-accent" : "bg-transparent group-hover:bg-accent/60 group-focus-visible:bg-accent")} />
        </div>
      </div>
      <div className="min-w-0">{children}</div>
    </div>
  );
}
