import { afterEach, describe, expect, it, vi } from "vitest";
import { act, render, screen } from "@testing-library/react";
import { FIT_SLACK, NARROW_WIDTH, nextFit, useFitsInline } from "./useFitsInline";

describe("whether the actions fit", () => {
  it("compacts when the full row is wider than the room", () => {
    expect(nextFit("full", 1300, 1400)).toBe("full");
    expect(nextFit("full", 1300, 1300)).toBe("full");
    expect(nextFit("full", 1300, 1299)).toBe("compact");
  });

  it("asks for some room to spare before the labels come back", () => {
    expect(nextFit("compact", 1300, 1300)).toBe("compact");
    expect(nextFit("compact", 1300, 1300 + FIT_SLACK - 1)).toBe("compact");
    expect(nextFit("compact", 1300, 1300 + FIT_SLACK)).toBe("full");
  });

  it("wraps with labels on a phone, and leaves it again", () => {
    expect(nextFit("full", 1300, NARROW_WIDTH - 1)).toBe("wrap");
    expect(nextFit("compact", 1300, 390)).toBe("wrap");
    expect(nextFit("wrap", 1300, 900)).toBe("compact");
    expect(nextFit("wrap", 1300, 1400)).toBe("full");
  });

  it("changes nothing while nothing is measured", () => {
    expect(nextFit("full", 0, 800)).toBe("full");
    expect(nextFit("compact", 1300, 0)).toBe("compact");
  });
});

describe("useFitsInline", () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  function Row({ name }: { name: string }) {
    const { fit, areaRef, contentRef } = useFitsInline(name);
    return (
      <div ref={areaRef}>
        <div ref={contentRef}>{fit}</div>
      </div>
    );
  }

  it("follows the width, and measures again when the content changes", () => {
    let available = 1000;
    let needed = 1300;
    let resized = () => {};
    vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockImplementation(() => available);
    vi.spyOn(HTMLElement.prototype, "offsetWidth", "get").mockImplementation(() => needed);
    vi.stubGlobal(
      "ResizeObserver",
      class {
        constructor(callback: () => void) {
          resized = callback;
        }
        observe() {}
        disconnect() {}
      },
    );
    const view = render(<Row name="a" />);
    expect(screen.getByText("compact")).toBeInTheDocument();
    available = 1400;
    act(() => resized());
    expect(screen.getByText("full")).toBeInTheDocument();
    available = 1000;
    act(() => resized());
    expect(screen.getByText("compact")).toBeInTheDocument();
    needed = 900;
    view.rerender(<Row name="b" />);
    expect(screen.getByText("full")).toBeInTheDocument();
  });
});
