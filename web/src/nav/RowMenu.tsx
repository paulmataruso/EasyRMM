import { useEffect, useId, useLayoutEffect, useRef, useState, type KeyboardEvent, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { ChevronRight } from "lucide-react";
import { cx } from "../components/ui";

export interface RowMenuItem {
  key: string;
  label: string;
  icon?: ReactNode;
  tone?: "danger";
  /** Not chosen when pressed (a placeholder such as "Loading…"); the item stays in the menu and stays focusable. */
  disabled?: boolean;
  /** An item with a submenu opens it instead of choosing; its items are chosen like the row menu's own. */
  submenu?: RowMenuItem[];
  onSelect?: () => void;
}

const WIDTH = 208;
const SUBMENU_WIDTH = 288;

/**
 * A row's menu in the tree (ADR-0069): the keyboard and screen-reader way to move a device, create a group, or
 * rename and delete one. Opens beside the row, closes on Escape, on a press elsewhere and when an item is chosen;
 * focus returns to the row. An item may open a submenu: Right arrow or Enter opens it, Left arrow or Escape closes it
 * and returns to the item.
 */
export function RowMenu({ anchor, label, items, onClose }: { anchor: HTMLElement; label: string; items: RowMenuItem[]; onClose: (returnFocus: boolean) => void }) {
  const menu = useRef<HTMLDivElement>(null);
  const [position, setPosition] = useState<{ left: number; top: number } | null>(null);
  const [openSub, setOpenSub] = useState<string | null>(null);
  const focusSub = useRef(false);
  const base = useId();

  useLayoutEffect(() => {
    const r = anchor.getBoundingClientRect();
    const left = Math.max(8, Math.min(r.left + 24, window.innerWidth - WIDTH - 8));
    const height = menu.current?.offsetHeight ?? items.length * 36 + 8;
    const top = r.bottom + height > window.innerHeight - 8 ? Math.max(8, r.top - height) : r.bottom;
    setPosition({ left, top });
  }, [anchor, items.length]);

  useEffect(() => {
    menu.current?.querySelector<HTMLElement>('[role="menuitem"]')?.focus();
    const away = (e: MouseEvent) => {
      if (!menu.current?.contains(e.target as Node)) onClose(false);
    };
    document.addEventListener("mousedown", away);
    return () => document.removeEventListener("mousedown", away);
  }, [onClose]);

  // A submenu opened from the keyboard takes focus once it is on screen.
  useEffect(() => {
    if (openSub && focusSub.current) {
      focusSub.current = false;
      menu.current?.querySelector<HTMLElement>('[data-submenu="' + openSub + '"] [role="menuitem"]')?.focus();
    }
  }, [openSub]);

  const flip = (position?.left ?? 0) + WIDTH + SUBMENU_WIDTH > window.innerWidth - 8;

  function open(key: string, withFocus: boolean) {
    focusSub.current = withFocus;
    setOpenSub(key);
  }

  /** Closes the submenu and returns to its item. */
  function closeSub(returnTo: HTMLElement | null | undefined) {
    setOpenSub(null);
    returnTo?.focus();
  }

  function onKeyDown(e: KeyboardEvent) {
    const active = document.activeElement as HTMLElement | null;
    const here = active?.closest<HTMLElement>('[role="menu"]');
    const inSub = here !== null && here !== undefined && here !== menu.current;
    const els = here ? [...here.querySelectorAll<HTMLElement>('[role="menuitem"]')].filter((el) => el.closest('[role="menu"]') === here) : [];
    const i = active ? els.indexOf(active) : -1;
    const parent = inSub ? menu.current?.querySelector<HTMLElement>(`[aria-controls="${here.id}"]`) : null;
    switch (e.key) {
      case "Escape":
        e.preventDefault();
        e.stopPropagation();
        if (inSub) return closeSub(parent);
        return onClose(true);
      case "Tab":
        e.preventDefault();
        e.stopPropagation();
        return onClose(true);
      case "ArrowLeft":
        if (!inSub) return;
        e.preventDefault();
        return closeSub(parent);
      case "ArrowRight": {
        const key = active?.dataset.submenuKey;
        if (!key) return;
        e.preventDefault();
        return open(key, true);
      }
      case "ArrowDown":
        e.preventDefault();
        return els[(i + 1) % els.length]?.focus();
      case "ArrowUp":
        e.preventDefault();
        return els[(i - 1 + els.length) % els.length]?.focus();
      case "Home":
        e.preventDefault();
        return els[0]?.focus();
      case "End":
        e.preventDefault();
        return els.at(-1)?.focus();
    }
  }

  function choose(it: RowMenuItem) {
    if (it.disabled) return;
    if (it.submenu) return open(it.key, true);
    onClose(false);
    it.onSelect?.();
  }

  return createPortal(
    <div
      ref={menu}
      role="menu"
      aria-label={label}
      onKeyDown={onKeyDown}
      style={{ left: position?.left ?? -9999, top: position?.top ?? 0, width: WIDTH }}
      className="popover-enter fixed z-50 rounded-lg border border-line bg-surface p-1 text-fg shadow-xl"
    >
      {items.map((it) => {
        const button = (
          <button
            key={it.key}
            type="button"
            role="menuitem"
            tabIndex={-1}
            aria-disabled={it.disabled || undefined}
            aria-haspopup={it.submenu ? "menu" : undefined}
            aria-expanded={it.submenu ? openSub === it.key : undefined}
            aria-controls={it.submenu && openSub === it.key ? `${base}-${it.key}` : undefined}
            data-submenu-key={it.submenu ? it.key : undefined}
            onClick={() => choose(it)}
            className={cx(
              "flex min-h-9 w-full items-center gap-2 rounded-md px-2.5 py-1 text-left text-sm hover:bg-hover focus:bg-hover focus:outline-none",
              it.tone === "danger" && "text-danger",
              it.disabled && "text-muted",
            )}
          >
            {it.icon && <span className="text-muted">{it.icon}</span>}
            <span className="min-w-0 flex-1">{it.label}</span>
            {it.submenu && <ChevronRight className="size-4 text-muted" aria-hidden />}
          </button>
        );
        if (!it.submenu) return button;
        const id = `${base}-${it.key}`;
        return (
          <div key={it.key} className="relative" onMouseEnter={() => open(it.key, false)}>
            {button}
            {openSub === it.key && (
              <div
                id={id}
                role="menu"
                aria-label={it.label}
                data-submenu={it.key}
                style={{ width: SUBMENU_WIDTH }}
                className={cx("absolute top-0 rounded-lg border border-line bg-surface p-1 shadow-xl", flip ? "right-full mr-1" : "left-full ml-1")}
              >
                {it.submenu.map((sub) => (
                  <button
                    key={sub.key}
                    type="button"
                    role="menuitem"
                    tabIndex={-1}
                    aria-disabled={sub.disabled || undefined}
                    onClick={() => choose(sub)}
                    className={cx(
                      "flex min-h-9 w-full items-center gap-2 rounded-md px-2.5 py-1 text-left text-sm hover:bg-hover focus:bg-hover focus:outline-none",
                      sub.disabled && "text-muted",
                    )}
                  >
                    {sub.icon && <span className="text-muted">{sub.icon}</span>}
                    <span className="min-w-0 flex-1 break-words">{sub.label}</span>
                  </button>
                ))}
              </div>
            )}
          </div>
        );
      })}
    </div>,
    document.body,
  );
}
