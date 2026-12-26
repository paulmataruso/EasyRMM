import type { ReactNode } from "react";

/**
 * The cards of an Overview in one, two or three columns by the width the page has, filled one card after another so the
 * columns end at about the same height. A card that shows nothing leaves no gap.
 */
export function CardColumns({ children }: { children: ReactNode }) {
  return (
    <div className="@container">
      <div className="columns-1 gap-5 *:mb-5 *:break-inside-avoid @3xl:columns-2 @[68rem]:columns-3">{children}</div>
    </div>
  );
}
