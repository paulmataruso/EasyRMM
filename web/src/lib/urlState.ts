import { useCallback, useEffect, useRef } from "react";
import { useLocation, useSearchParams } from "react-router";

export type UrlValue = string | number | boolean | null | undefined;

/**
 * The change on its way to a page: the query the last change asked for (`to`), and the queries it is ahead of
 * (`behind`: the one the first change started from, and each one a later change replaced). React Router hands a
 * functional update the parameters of the render whose handler made it, and React renders a navigation as a
 * transition: it may be a while before the page shows a change, and until it does the handlers on the page are an
 * older render's. A change made through them has to build on the one on its way, not on what that render knew, or
 * the first change is lost: a handler that sets the URL twice, or someone changing two filters before the page has
 * shown the first. Shared by every component.
 */
let pending: { path: string; to: string; behind: Set<string> } | null = null;

/** Filter state kept in the URL so views are linkable and survive reloads. */
export function useUrlState() {
  const [params, setParams] = useSearchParams();
  const { pathname } = useLocation();
  const shown = params.toString();

  // The change has arrived, or the router has gone elsewhere, once a render with a query the change is not ahead of
  // is on the page. Only then: React can run this function for the new query long before it puts that render on the
  // page (and may never), so nothing is settled while rendering.
  const path = useRef(pathname);
  useEffect(() => {
    path.current = pathname;
    if (pending && (pending.path !== pathname || !pending.behind.has(shown))) pending = null;
  }, [pathname, shown]);
  // A change that never arrived goes with the page it was for, so that coming back does not find it.
  useEffect(
    () => () => {
      if (pending && pending.path === path.current) pending = null;
    },
    [],
  );

  const get = useCallback((key: string, fallback = ""): string => params.get(key) ?? fallback, [params]);

  const write = useCallback(
    (updates: Record<string, UrlValue>, replace: boolean, state?: unknown) => {
      setParams(
        (prev) => {
          const from = prev.toString();
          const ahead = pending && pending.path === pathname && (pending.to === from || pending.behind.has(from)) ? pending : null;
          const next = new URLSearchParams(ahead ? ahead.to : from);
          for (const [key, value] of Object.entries(updates)) {
            if (value === null || value === undefined || value === "" || value === false) next.delete(key);
            else next.set(key, String(value));
          }
          const to = next.toString();
          const behind = new Set(ahead ? [...ahead.behind, ahead.to, from] : [from]);
          behind.delete(to);
          pending = { path: pathname, to, behind };
          return next;
        },
        { replace, state },
      );
    },
    [setParams, pathname],
  );

  /** A refinement of what is on show (a search, a filter, a sort, a page): it replaces the history entry. */
  const set = useCallback((updates: Record<string, UrlValue>) => write(updates, true), [write]);

  /**
   * A move to somewhere (a tab, a record, a tree node): it adds a history entry, so Back returns from it. Asking for
   * what is already shown adds none.
   */
  const go = useCallback(
    (updates: Record<string, UrlValue>, state?: unknown) => {
      const same = Object.entries(updates).every(([key, value]) => (params.get(key) ?? "") === (value === false ? "" : String(value ?? "")));
      if (!same) write(updates, false, state);
    },
    [params, write],
  );

  return { params, get, set, go };
}

/** One of a page's views, kept in `?key=`: the first of `values` when the URL names none. Choosing one can be gone back from. */
export function useUrlChoice<T extends string>(key: string, values: readonly [T, ...T[]]): [T, (value: T) => void] {
  const url = useUrlState();
  const named = url.get(key);
  const value = (values as readonly string[]).includes(named) ? (named as T) : values[0];
  return [value, (next: T) => url.go({ [key]: next === values[0] ? null : next })];
}
