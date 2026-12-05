/**
 * The width the operator gives the main sidebar by dragging its edge (large screens only). It is a number of pixels, or
 * nothing for the automatic width (nav/width.ts). A width the operator chose wins over a tree's automatic width until
 * they reset it. Narrow enough, the sidebar turns into a rail of icons. The width is kept per browser.
 */

/** The width of the icon rail, in CSS pixels. */
export const RAIL_WIDTH = 56;
/** The narrowest full sidebar: the main menu's 15rem. */
export const MIN_WIDTH = 240;
/** The widest the operator can make it. */
export const MAX_WIDTH = 480;
/** Dragged narrower than this, the sidebar snaps to the rail; between the rail and the minimum there is no stop. */
export const RAIL_BELOW = 148;
/** One arrow key press, in pixels. */
export const STEP = 16;

export const WIDTH_KEY = "easyrmm.sidebar.width";

/** The width a drag or key lands on: the rail below the threshold, otherwise within the minimum and the maximum. */
export function clampWidth(w: number): number {
  if (!Number.isFinite(w)) return MIN_WIDTH;
  if (w < RAIL_BELOW) return RAIL_WIDTH;
  return Math.min(MAX_WIDTH, Math.max(MIN_WIDTH, Math.round(w)));
}

export function isRail(width: number | null): boolean {
  return width !== null && width <= RAIL_WIDTH;
}

/** The stored width, or null (automatic) when none is stored, it is not a number, or storage is not available. */
export function loadWidth(): number | null {
  try {
    const raw = localStorage.getItem(WIDTH_KEY);
    if (raw === null) return null;
    const n = Number(raw);
    return Number.isFinite(n) ? clampWidth(n) : null;
  } catch {
    return null;
  }
}

/** Keeps the width; null removes it, which is the reset to the automatic width. */
export function storeWidth(width: number | null): void {
  try {
    if (width === null) localStorage.removeItem(WIDTH_KEY);
    else localStorage.setItem(WIDTH_KEY, String(clampWidth(width)));
  } catch {
    // storage is blocked: the width lasts until the page closes
  }
}

/**
 * What a key does to the handle, given the sidebar's width now: a new width, "reset" for the automatic width, or
 * undefined when the key is not the handle's.
 */
export function keyWidth(key: string, current: number): number | "reset" | undefined {
  switch (key) {
    case "ArrowLeft":
      // from the minimum one step goes to the rail
      return current <= MIN_WIDTH ? RAIL_WIDTH : clampWidth(current - STEP);
    case "ArrowRight":
      return current <= RAIL_WIDTH ? MIN_WIDTH : clampWidth(current + STEP);
    case "Home":
      return RAIL_WIDTH;
    case "End":
      return MAX_WIDTH;
    case "Enter":
      return "reset";
    default:
      return undefined;
  }
}
