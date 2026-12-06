import { createContext, useContext, useEffect, useRef, type ReactNode } from "react";
import { Button, cx } from "../../../../../components/ui";

/** What a part of the editor has staged and not yet saved: how many changes, and how to review (save) or drop them. */
export interface Staged {
  count: number;
  review: () => void;
  discard: () => void;
}

interface Hosted {
  key: string;
  set: (key: string, staged: Staged | null) => void;
}

const Ctx = createContext<Hosted | null>(null);

/** Marks the part of the editor a pane belongs to, so what it stages shows in the editor's Pending changes bar under that key. */
export function PendingHost({ nodeKey, set, children }: { nodeKey: string; set: Hosted["set"]; children: ReactNode }) {
  return <Ctx.Provider value={{ key: nodeKey, set }}>{children}</Ctx.Provider>;
}

/**
 * A pane that collects changes before it saves them reports them here. The editor shows them in its Pending changes bar, keeps the pane
 * alive while it holds some, and calls `review` (which opens the usual review dialog) or `discard` from there.
 */
export function useStaged(count: number, review: () => void, discard: () => void) {
  const host = useContext(Ctx);
  const latest = useRef({ review, discard });
  latest.current = { review, discard };
  const key = host?.key;
  const set = host?.set;
  useEffect(() => {
    if (!set || key === undefined) return;
    set(key, count > 0 ? { count, review: () => latest.current.review(), discard: () => latest.current.discard() } : null);
  }, [count, key, set]);
  useEffect(() => () => {
    if (set && key !== undefined) set(key, null);
  }, [key, set]);
}

/** The bar above the editor's panes: one row for each pane with staged changes. Nothing shows when nothing is staged. */
export function PendingBar({ entries, className }: { entries: { key: string; label: string; staged: Staged }[]; className?: string }) {
  if (entries.length === 0) return null;
  const total = entries.reduce((n, e) => n + e.staged.count, 0);
  return (
    <div role="region" aria-label="Pending changes" className={cx("flex flex-wrap items-center gap-x-4 gap-y-2 rounded-md border border-line bg-warn-soft px-3 py-2 text-sm", className)}>
      <span className="font-semibold text-fg">Pending changes ({total})</span>
      {entries.map((e) => (
        <span key={e.key} className="flex flex-wrap items-center gap-2">
          <span className="text-muted">{e.label}: {e.staged.count}</span>
          <Button size="sm" variant="primary" onClick={e.staged.review}>Review and save…</Button>
          <Button size="sm" onClick={e.staged.discard}>Discard</Button>
        </span>
      ))}
    </div>
  );
}
