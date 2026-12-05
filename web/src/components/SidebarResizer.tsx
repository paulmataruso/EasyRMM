import { useRef, useState, type KeyboardEvent, type PointerEvent } from "react";
import { clampWidth, keyWidth, MAX_WIDTH, RAIL_WIDTH } from "../nav/resize";
import { cx } from "./ui";

/**
 * The drag handle on the main sidebar's right edge (large screens). Dragging, the arrow keys, Home and End change the
 * width; a double click or Enter goes back to the automatic width. `current` reads the sidebar's width in pixels now.
 */
export function SidebarResizer({ current, onChange, onReset }: { current: () => number; onChange: (width: number) => void; onReset: () => void }) {
  const [dragging, setDragging] = useState(false);
  const [now, setNow] = useState<number | null>(null);
  const left = useRef(0);

  function start(e: PointerEvent<HTMLDivElement>) {
    if (e.button !== 0) return;
    const aside = e.currentTarget.parentElement;
    left.current = aside ? aside.getBoundingClientRect().left : 0;
    e.currentTarget.setPointerCapture(e.pointerId);
    setDragging(true);
  }
  function move(e: PointerEvent<HTMLDivElement>) {
    if (!dragging) return;
    const w = clampWidth(e.clientX - left.current);
    setNow(w);
    onChange(w);
  }
  function stop(e: PointerEvent<HTMLDivElement>) {
    if (!dragging) return;
    if (e.currentTarget.hasPointerCapture(e.pointerId)) e.currentTarget.releasePointerCapture(e.pointerId);
    setDragging(false);
  }
  function key(e: KeyboardEvent<HTMLDivElement>) {
    const r = keyWidth(e.key, current());
    if (r === undefined) return;
    e.preventDefault();
    if (r === "reset") {
      setNow(null);
      onReset();
    } else {
      setNow(r);
      onChange(r);
    }
  }

  return (
    <div
      role="separator"
      aria-orientation="vertical"
      aria-label="Resize the main menu"
      aria-valuenow={now ?? undefined}
      aria-valuemin={RAIL_WIDTH}
      aria-valuemax={MAX_WIDTH}
      tabIndex={0}
      onPointerDown={start}
      onPointerMove={move}
      onPointerUp={stop}
      onPointerCancel={stop}
      onLostPointerCapture={() => setDragging(false)}
      onDoubleClick={() => {
        setNow(null);
        onReset();
      }}
      onKeyDown={key}
      onFocus={() => setNow(current())}
      title="Drag to resize. Double-click to reset."
      data-testid="sidebar-resizer"
      className={cx(
        "group absolute inset-y-0 -right-1 z-20 hidden w-2 cursor-col-resize touch-none select-none lg:block",
        dragging && "z-30",
      )}
    >
      <span
        aria-hidden
        className={cx("absolute inset-y-0 left-1/2 w-0.5 -translate-x-1/2 transition-colors", dragging ? "bg-accent" : "bg-transparent group-hover:bg-accent/60 group-focus-visible:bg-accent")}
      />
    </div>
  );
}
