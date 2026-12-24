import { useLayoutEffect, useRef, useState } from "react";

/**
 * How a row of actions is shown: at full size on one line, compact (some labels given up) when that does not fit, or
 * at full size and wrapping on a phone-narrow page, where icons alone would be hard to tell apart by touch.
 */
export type Fit = "full" | "compact" | "wrap";

/** Below this width in pixels the actions wrap with their labels. */
export const NARROW_WIDTH = 600;
/** How much room beyond the full width is wanted before labels come back, so that the row does not flicker. */
export const FIT_SLACK = 24;

/** The fit for a row that needs `needed` pixels at full size and has `available`. Nothing measured changes nothing. */
export function nextFit(current: Fit, needed: number, available: number): Fit {
  if (needed <= 0 || available <= 0) return current;
  if (available < NARROW_WIDTH) return "wrap";
  if (current === "compact") return available >= needed + FIT_SLACK ? "full" : "compact";
  return needed > available ? "compact" : "full";
}

/**
 * Watches whether the content of `contentRef` fits the width of `areaRef`. While the fit is "full" the content must be
 * laid out at its natural width (one line, as wide as it needs): that is where the needed width is read. `key` names
 * what the content holds; when it changes the content is shown at full size and measured again, before it is painted.
 */
export function useFitsInline(key: string) {
  const [area, areaRef] = useState<HTMLDivElement | null>(null);
  const [content, contentRef] = useState<HTMLDivElement | null>(null);
  const [state, setState] = useState<{ key: string; fit: Fit }>({ key, fit: "full" });
  const fit = state.key === key ? state.fit : "full";
  const needed = useRef(0);

  useLayoutEffect(() => {
    if (!area || !content) return;
    const measure = () => {
      if (fit === "full") needed.current = content.offsetWidth;
      const next = nextFit(fit, needed.current, area.clientWidth);
      if (next !== fit) setState({ key, fit: next });
    };
    measure();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(measure);
    observer.observe(area);
    observer.observe(content);
    return () => observer.disconnect();
  }, [area, content, fit, key]);

  return { fit, areaRef, contentRef };
}
