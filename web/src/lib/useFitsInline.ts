import { useLayoutEffect, useRef, useState } from "react";

/**
 * How a row of actions is shown: everything labelled on one line ("full"), some labels given up ("compact"), those
 * actions gathered into one menu ("menu") when even that does not fit, or labelled and wrapping on a phone-narrow page,
 * where icons alone would be hard to tell apart by touch ("wrap").
 */
export type Fit = "full" | "compact" | "menu" | "wrap";

/** The one-line widths of the two forms that have to be measured, in pixels; 0 while not measured. */
export interface NeededWidths {
  full: number;
  compact: number;
}

/** Below this width in pixels the actions wrap with their labels. */
export const NARROW_WIDTH = 600;
/** How much room beyond a form's width is wanted before going back to it, so that the row does not flicker. */
export const FIT_SLACK = 24;

/** The fit for a row that has `available` pixels. Nothing measured changes nothing. */
export function nextFit(current: Fit, needed: NeededWidths, available: number): Fit {
  if (needed.full <= 0 || available <= 0) return current;
  if (available < NARROW_WIDTH) return "wrap";
  // Going back to labels, or from the menu to icons, takes the slack as well.
  const gaveUpLabels = current === "compact" || current === "menu";
  if (available >= needed.full + (gaveUpLabels ? FIT_SLACK : 0)) return "full";
  // Not measured yet: show the compact form, which measures it.
  if (needed.compact <= 0) return "compact";
  return available >= needed.compact + (current === "menu" ? FIT_SLACK : 0) ? "compact" : "menu";
}

/**
 * Watches which form of the content of `contentRef` fits the width of `areaRef`. While the fit is "full" or "compact"
 * the content must be laid out at its natural width (one line, as wide as it needs): that is where the needed widths
 * are read. `key` names what the content holds; when it changes the content is shown in full and measured again, before
 * it is painted.
 */
export function useFitsInline(key: string) {
  const [area, areaRef] = useState<HTMLDivElement | null>(null);
  const [content, contentRef] = useState<HTMLDivElement | null>(null);
  const [state, setState] = useState<{ key: string; fit: Fit }>({ key, fit: "full" });
  const fit = state.key === key ? state.fit : "full";
  const measured = useRef({ key, full: 0, compact: 0 });

  useLayoutEffect(() => {
    if (!area || !content) return;
    if (measured.current.key !== key) measured.current = { key, full: 0, compact: 0 };
    const measure = () => {
      if (fit === "full" || fit === "compact") measured.current[fit] = content.offsetWidth;
      const next = nextFit(fit, measured.current, area.clientWidth);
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
