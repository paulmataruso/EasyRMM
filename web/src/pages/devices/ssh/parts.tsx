import { useState, type HTMLAttributes, type MouseEvent, type ReactNode } from "react";
import { MoreHorizontal } from "lucide-react";
import { IconButton, Mono } from "../../../components/ui";
import { RowMenu, type RowMenuItem } from "../../../nav/RowMenu";
import { fingerprintShort } from "./sshTypes";

/**
 * The one right-click menu of a row (ADR-0069): the row opens it on a right click, the "Actions" button on a click, and
 * the first cell's button on the Menu key or Shift+F10. `rowProps(item)` goes on the `tr`, `trigger(item, name)` in the
 * last cell, and `menu` once anywhere in the panel.
 */
export function useRowMenu<T>(label: (item: T) => string, items: (item: T) => RowMenuItem[]) {
  const [open, setOpen] = useState<{ item: T; anchor: HTMLElement } | null>(null);
  const rowProps = (item: T): HTMLAttributes<HTMLTableRowElement> => ({
    "aria-haspopup": "menu",
    onContextMenu: (e: MouseEvent<HTMLTableRowElement>) => {
      e.preventDefault();
      setOpen({ item, anchor: e.currentTarget });
    },
  });
  const trigger = (item: T, name: string): ReactNode => (
    <IconButton label={`Actions for ${name}`} onClick={(e) => setOpen({ item, anchor: e.currentTarget })}>
      <MoreHorizontal className="size-4" aria-hidden />
    </IconButton>
  );
  const menu = open ? <RowMenu anchor={open.anchor} label={label(open.item)} items={items(open.item)} onClose={() => setOpen(null)} /> : null;
  return { rowProps, trigger, menu };
}

/** A fingerprint in short form with the whole of it as its title. */
export function Fingerprint({ value }: { value: string }) {
  return (
    <span title={value}>
      <Mono>{fingerprintShort(value)}</Mono>
    </span>
  );
}

/** A random ID for a change: the preview and the apply that follows carry the same one. */
export function newOpId(): string {
  const c = globalThis.crypto;
  if (typeof c?.randomUUID === "function") return c.randomUUID();
  const hex = (n: number) => Array.from({ length: n }, () => Math.floor(Math.random() * 16).toString(16)).join("");
  return `${hex(8)}-${hex(4)}-4${hex(3)}-a${hex(3)}-${hex(12)}`;
}

/** Why an action is not offered, or null: the keystore's state and the caller's rights, in words. */
export function whyNot(opts: { canChange: boolean; needsSeal?: boolean; canSeal?: boolean; needsOpen?: boolean; canOpen?: boolean; canRevert?: boolean; needsRevert?: boolean }): string | null {
  if (!opts.canChange) return "Changing SSH needs the device hardening permission.";
  if (opts.needsRevert && opts.canRevert === false) return "This computer cannot put a change back by itself.";
  if (opts.needsSeal && !opts.canSeal) return "The keystore cannot seal a key yet. See the note above.";
  if (opts.needsOpen && !opts.canOpen) return "The keystore must be open to read a key back. See the note above.";
  return null;
}
