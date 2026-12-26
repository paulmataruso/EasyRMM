import { useLocation, useNavigate, useSearchParams } from "react-router";

/** History state of a link or move to a new or edit form from the page the form returns to. */
export const FROM_PARENT = { fromParent: true };

/**
 * Leaving a form that is its own history entry, so Back never returns to it stale. `to` is where it ends up. When that
 * is the page the form was opened from (`back`), the form's entry is stepped off; otherwise it is replaced.
 */
export function useLeaveForm(): (to: string | Record<string, string | null>, back: boolean) => void {
  const navigate = useNavigate();
  const location = useLocation();
  const [params] = useSearchParams();
  return (to, back) => {
    if (back && (location.state as { fromParent?: unknown } | null)?.fromParent === true) {
      void navigate(-1);
      return;
    }
    if (typeof to === "string") {
      void navigate(to, { replace: true });
      return;
    }
    const next = new URLSearchParams(params);
    for (const [key, value] of Object.entries(to)) {
      if (value === null) next.delete(key);
      else next.set(key, value);
    }
    void navigate({ search: next.toString() }, { replace: true });
  };
}
