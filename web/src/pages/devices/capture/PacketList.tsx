import { useEffect, useRef, useState, type KeyboardEvent } from "react";
import { cx } from "../../../components/ui";
import type { PacketRow } from "./captureText";

/** The height of a row; the list draws only the rows in view, so a capture of any length scrolls at once. */
export const ROW_HEIGHT = 24;
const OVERSCAN = 20;
/** The widths of the default columns (No., Time, Source, Destination, Protocol, Length); the last, Info, takes the rest. */
const WIDTHS = ["4.5rem", "6.5rem", "11rem", "11rem", "6rem", "4.5rem"];

/**
 * The packet list, in Wireshark's layout: a row for each packet with a colour for its protocol, the arrow keys
 * to move, and only the rows in view drawn. It asks for the rows it needs and the page loads them.
 */
export function PacketList({ columns, total, row, ensure, selected, onSelect, height = 320, label }: {
  columns: string[];
  total: number;
  row: (index: number) => PacketRow | undefined;
  ensure: (from: number, to: number) => void;
  selected: number | null;
  onSelect: (frame: number, index: number) => void;
  height?: number;
  label: string;
}) {
  const box = useRef<HTMLDivElement>(null);
  const [top, setTop] = useState(0);
  const [size, setSize] = useState(height);
  const first = Math.max(0, Math.floor(top / ROW_HEIGHT) - OVERSCAN);
  const last = Math.min(total - 1, Math.ceil((top + size) / ROW_HEIGHT) + OVERSCAN);

  useEffect(() => {
    if (last >= first) ensure(first, last);
  }, [first, last, ensure]);

  useEffect(() => {
    const el = box.current;
    if (!el) return;
    setSize(el.clientHeight || height);
    if (typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver(() => setSize(el.clientHeight || height));
    ro.observe(el);
    return () => ro.disconnect();
  }, [height]);

  const selectedIndex = (() => {
    if (selected === null) return -1;
    for (let i = first; i <= last; i++) if (row(i)?.num === selected) return i;
    return -1;
  })();

  function move(by: number) {
    const from = selectedIndex < 0 ? (by > 0 ? -1 : total) : selectedIndex;
    const next = Math.min(total - 1, Math.max(0, from + by));
    const r = row(next);
    if (r) onSelect(r.num, next);
    const el = box.current;
    if (el) {
      if (next * ROW_HEIGHT < el.scrollTop) el.scrollTop = next * ROW_HEIGHT;
      else if ((next + 1) * ROW_HEIGHT > el.scrollTop + el.clientHeight) el.scrollTop = (next + 1) * ROW_HEIGHT - el.clientHeight;
    }
  }

  function onKey(e: KeyboardEvent) {
    if (e.key === "ArrowDown") move(1);
    else if (e.key === "ArrowUp") move(-1);
    else if (e.key === "PageDown") move(Math.max(1, Math.floor(size / ROW_HEIGHT) - 1));
    else if (e.key === "PageUp") move(-Math.max(1, Math.floor(size / ROW_HEIGHT) - 1));
    else if (e.key === "Home") move(-total);
    else if (e.key === "End") move(total);
    else return;
    e.preventDefault();
  }

  const cols = columns.length > 0 ? columns : ["No.", "Time", "Source", "Destination", "Protocol", "Length", "Info"];
  const grid = cols.map((_, i) => (i < cols.length - 1 ? (WIDTHS[i] ?? "8rem") : "minmax(16rem, 1fr)")).join(" ");
  const rows = [];
  for (let i = first; i <= last; i++) {
    const r = row(i);
    rows.push(
      <div
        key={i}
        role="row"
        aria-rowindex={i + 2}
        aria-selected={r !== undefined && r.num === selected}
        onClick={() => r && onSelect(r.num, i)}
        style={{ top: i * ROW_HEIGHT, height: ROW_HEIGHT, gridTemplateColumns: grid, background: r && r.num !== selected && r.bg ? `#${r.bg}` : undefined, color: r && r.num !== selected && r.fg ? `#${r.fg}` : undefined }}
        className={cx("absolute inset-x-0 grid cursor-default items-center gap-x-2 px-2 font-mono text-xs", r?.num === selected && "bg-accent text-white")}
      >
        {cols.map((name, c) => (
          <span key={name + c} role="gridcell" className="truncate">
            {r ? (r.c[c] ?? "") : c === cols.length - 1 ? "Loading…" : ""}
          </span>
        ))}
      </div>,
    );
  }
  return (
    <div role="grid" aria-label={label} aria-rowcount={total + 1} className="flex flex-col overflow-hidden rounded-md border border-line bg-surface">
      <div role="row" style={{ gridTemplateColumns: grid }} className="grid gap-x-2 border-b border-line bg-hover px-2 py-1 text-xs font-semibold">
        {cols.map((name, c) => (
          <span key={name + c} role="columnheader" className="truncate">
            {name}
          </span>
        ))}
      </div>
      <div ref={box} tabIndex={0} onKeyDown={onKey} onScroll={(e) => setTop(e.currentTarget.scrollTop)} style={{ height }} className="relative overflow-auto focus-visible:outline-2 focus-visible:outline-accent">
        <div style={{ height: total * ROW_HEIGHT }} className="relative">
          {total === 0 ? <p className="p-3 text-sm text-muted">No packets match.</p> : rows}
        </div>
      </div>
    </div>
  );
}
