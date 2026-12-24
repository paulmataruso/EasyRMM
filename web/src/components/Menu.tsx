import { Fragment, useEffect, useId, useLayoutEffect, useRef, useState, type KeyboardEvent, type ReactNode } from "react";
import { Link } from "react-router";
import { ChevronDown } from "lucide-react";
import { Button, cx, type ButtonVariant } from "./ui";

export interface MenuItem {
  id: string;
  label: ReactNode;
  icon?: ReactNode;
  /** A route to follow; otherwise onSelect runs. */
  to?: string;
  onSelect?: () => void;
  /** Why the item cannot be used now: it is shown, disabled, with these words. */
  disabledReason?: string;
  /** An action that destroys something: shown in red. */
  danger?: boolean;
  /** Set apart from the items above by a line. */
  separated?: boolean;
}

const itemClasses =
  "flex w-full items-center gap-2 rounded-md px-2.5 py-1.5 text-left text-sm text-fg whitespace-nowrap hover:bg-hover focus:bg-hover focus-visible:outline-none";

/**
 * A button that opens a short menu of actions (WAI-ARIA menu button): the first item takes focus when it opens,
 * arrow keys, Home and End move between items, Escape closes it and returns focus to the button, and a click
 * outside or Tab closes it.
 */
export function MenuButton({ items, children, icon, iconOnly, variant = "secondary", size = "md", label, className, onMain, mainDisabled, mainTitle }: {
  items: MenuItem[];
  children?: ReactNode;
  icon?: ReactNode;
  /** A button (the main one, when split) that is its icon alone, named and hinted by `label`. */
  iconOnly?: boolean;
  variant?: ButtonVariant;
  size?: "sm" | "md";
  /** Accessible name of the menu, e.g. "Open Terminal". */
  label: string;
  className?: string;
  /** Makes it a split button: the main button runs this at once, and a small arrow beside it opens the menu of the other ways. */
  onMain?: () => void;
  mainDisabled?: boolean;
  mainTitle?: string;
}) {
  const [open, setOpen] = useState(false);
  const [alignLeft, setAlignLeft] = useState(false);
  const [shift, setShift] = useState(0);
  const wrapper = useRef<HTMLDivElement>(null);
  const button = useRef<HTMLButtonElement>(null);
  const menu = useRef<HTMLDivElement>(null);
  const menuId = useId();

  const entries = () => Array.from(menu.current?.querySelectorAll<HTMLElement>('[role="menuitem"]') ?? []);

  useLayoutEffect(() => {
    if (!open) {
      setAlignLeft(false);
      setShift(0);
      return;
    }
    // Right-aligned under the button unless that would run off the left edge; then left-aligned, and moved back
    // inside if that would run off the right (a button in the middle of a narrow page).
    const panel = menu.current?.getBoundingClientRect();
    if (panel && panel.left < 8 && wrapper.current) {
      setAlignLeft(true);
      setShift(Math.min(0, window.innerWidth - 8 - wrapper.current.getBoundingClientRect().left - panel.width));
    }
    entries()[0]?.focus();
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const onPointerDown = (e: PointerEvent) => {
      if (!wrapper.current?.contains(e.target as Node)) setOpen(false);
    };
    document.addEventListener("pointerdown", onPointerDown);
    return () => document.removeEventListener("pointerdown", onPointerDown);
  }, [open]);

  function close(returnFocus: boolean) {
    setOpen(false);
    if (returnFocus) button.current?.focus();
  }

  function onMenuKey(e: KeyboardEvent) {
    const list = entries();
    const index = list.indexOf(document.activeElement as HTMLElement);
    const move = (to: number) => {
      e.preventDefault();
      list[(to + list.length) % list.length]?.focus();
    };
    switch (e.key) {
      case "ArrowDown":
        return move(index + 1);
      case "ArrowUp":
        return move(index - 1);
      case "Home":
        return move(0);
      case "End":
        return move(list.length - 1);
      case "Escape":
        e.preventDefault();
        return close(true);
      case "Tab":
        return close(false);
    }
  }

  const arrow = (
    <ChevronDown className={cx("size-3.5 opacity-70 transition-transform", open && "rotate-180")} aria-hidden />
  );
  const toggleProps = {
    "aria-haspopup": "menu" as const,
    "aria-expanded": open,
    "aria-controls": open ? menuId : undefined,
    onClick: () => setOpen((o) => !o),
    onKeyDown: (e: KeyboardEvent) => {
      if ((e.key === "ArrowDown" || e.key === "ArrowUp") && !open) {
        e.preventDefault();
        setOpen(true);
      }
    },
  };

  return (
    <div ref={wrapper} className={cx("relative", onMain && "inline-flex")}>
      {onMain ? (
        <>
          {iconOnly ? (
            <Button variant={variant} size="icon" icon={icon} className={cx("rounded-r-none", className)} onClick={onMain} disabled={mainDisabled} aria-label={label} title={mainTitle ? `${label}: ${mainTitle}` : label} />
          ) : (
            <Button variant={variant} size={size} icon={icon} className={cx("rounded-r-none", className)} onClick={onMain} disabled={mainDisabled} title={mainTitle}>
              {children}
            </Button>
          )}
          <Button ref={button} variant={variant} size={size} className="-ml-px rounded-l-none border-l border-l-white/20 px-2!" aria-label={`${label}: other ways`} disabled={items.length === 0} {...toggleProps}>
            {arrow}
          </Button>
        </>
      ) : iconOnly ? (
        <Button ref={button} variant={variant} size="icon" icon={icon} className={className} aria-label={label} title={label} {...toggleProps} />
      ) : (
        <Button ref={button} variant={variant} size={size} icon={icon} className={className} {...toggleProps}>
          {children}
          {arrow}
        </Button>
      )}
      {open && (
        <div
          ref={menu}
          id={menuId}
          role="menu"
          aria-label={label}
          onKeyDown={onMenuKey}
          style={shift ? { marginLeft: shift } : undefined}
          className={cx("absolute top-full z-30 mt-1 min-w-48 rounded-lg border border-line bg-surface p-1 shadow-lg", alignLeft ? "left-0" : "right-0")}
        >
          {items.map((item) => (
            <Fragment key={item.id}>
              {item.separated && <div role="separator" className="my-1 border-t border-line" />}
              {item.disabledReason ? (
              // Still reachable with the keyboard, so that the reason can be read.
              <button type="button" role="menuitem" tabIndex={-1} aria-disabled="true" className={cx(itemClasses, "cursor-not-allowed")}>
                <span className="text-muted opacity-55">{item.icon}</span>
                <span>
                  <span className="opacity-55">{item.label}</span>
                  <span className="block max-w-60 text-xs whitespace-normal text-muted">{item.disabledReason}</span>
                </span>
              </button>
            ) : item.to ? (
              <Link to={item.to} role="menuitem" tabIndex={-1} className={itemClasses} onClick={() => setOpen(false)}>
                <span className="text-muted">{item.icon}</span>
                {item.label}
              </Link>
            ) : (
              <button
                type="button"
                role="menuitem"
                tabIndex={-1}
                className={cx(itemClasses, item.danger && "text-danger!")}
                onClick={() => {
                  close(true);
                  item.onSelect?.();
                }}
              >
                <span className={item.danger ? undefined : "text-muted"}>{item.icon}</span>
                {item.label}
              </button>
            )}
            </Fragment>
          ))}
        </div>
      )}
    </div>
  );
}
