import { useLayoutEffect, useRef, useState } from "react";

/**
 * The forms of a row of actions, widest first. Each is used when the ones before it do not fit on one line: everything
 * labelled ("full"), some actions as icons ("compact"), those in one menu ("menu"), the last button in that menu too
 * ("menuAll"), and the remaining buttons as icons ("icons").
 */
export const FITS = ["full", "compact", "menu", "menuAll", "icons"] as const;
export type Fit = (typeof FITS)[number];

/** The one-line width of each form in pixels; a form not yet measured has none. */
export type NeededWidths = Partial<Record<Fit, number>>;

/** How much room beyond a form's width is wanted before going back to it, so that the row does not flicker. */
export const FIT_SLACK = 8;

/**
 * The fit for a row that has `available` pixels: the widest form that fits. A form whose width is not known yet is
 * shown, which measures it. The narrowest is the last resort. Nothing measured changes nothing.
 */
export function nextFit(current: Fit, needed: NeededWidths, available: number): Fit {
  if (!needed.full || available <= 0) return current;
  const at = FITS.indexOf(current);
  const found = FITS.slice(0, -1).find((form, i) => {
    const width = needed[form];
    return !width || available >= width + (at > i ? FIT_SLACK : 0);
  });
  return found ?? "icons";
}

/**
 * Watches which form of the content of `contentRef` fits the width of `areaRef`. The content must be laid out at its
 * natural width (one line, as wide as it needs): that is where the needed widths are read. `key` names what the content
 * holds; when it changes the content is shown in full and measured again, before it is painted.
 */
export function useFitsInline(key: string) {
  const [area, areaRef] = useState<HTMLDivElement | null>(null);
  const [content, contentRef] = useState<HTMLDivElement | null>(null);
  const [state, setState] = useState<{ key: string; fit: Fit }>({ key, fit: "full" });
  const fit = state.key === key ? state.fit : "full";
  const measured = useRef<{ key: string; widths: NeededWidths }>({ key, widths: {} });

  useLayoutEffect(() => {
    if (!area || !content) return;
    if (measured.current.key !== key) measured.current = { key, widths: {} };
    const measure = () => {
      measured.current.widths[fit] = content.offsetWidth;
      const next = nextFit(fit, measured.current.widths, area.clientWidth);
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
