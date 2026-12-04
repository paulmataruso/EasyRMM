import { createContext, useContext, type ReactNode } from "react";
import { createPortal } from "react-dom";

/**
 * A column between the main sidebar and the page content that a page can fill (a device's sections). The layout
 * owns the element; a page renders into it with `SideNav`, so the column lives outside `<main>`, stays while the page
 * is open and is gone (zero width) when no page fills it. Without a layout (tests) the content renders in place.
 */
export const SideNavContext = createContext<HTMLElement | null>(null);

export function SideNav({ children }: { children: ReactNode }) {
  const slot = useContext(SideNavContext);
  return slot ? createPortal(children, slot) : <>{children}</>;
}
