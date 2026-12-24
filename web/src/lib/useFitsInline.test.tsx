import { afterEach, describe, expect, it, vi } from "vitest";
import { act, render, screen } from "@testing-library/react";
import { FIT_SLACK, NARROW_WIDTH, nextFit, useFitsInline } from "./useFitsInline";

describe("how the actions fit", () => {
  const needed = { full: 1300, compact: 900 };

  it("takes the first of labels, icons and one menu that fits", () => {
    expect(nextFit("full", needed, 1300)).toBe("full");
    expect(nextFit("full", needed, 1299)).toBe("compact");
    expect(nextFit("compact", needed, 900)).toBe("compact");
    expect(nextFit("compact", needed, 899)).toBe("menu");
    expect(nextFit("full", needed, 768)).toBe("menu");
  });

  it("shows the icons first where their width is not known yet", () => {
    expect(nextFit("full", { full: 1300, compact: 0 }, 768)).toBe("compact");
  });

  it("asks for some room to spare before going back", () => {
    expect(nextFit("compact", needed, 1300 + FIT_SLACK - 1)).toBe("compact");
    expect(nextFit("compact", needed, 1300 + FIT_SLACK)).toBe("full");
    expect(nextFit("menu", needed, 900 + FIT_SLACK - 1)).toBe("menu");
    expect(nextFit("menu", needed, 900 + FIT_SLACK)).toBe("compact");
    expect(nextFit("menu", needed, 1300 + FIT_SLACK)).toBe("full");
  });

  it("wraps with labels on a phone, and leaves it again", () => {
    expect(nextFit("full", needed, NARROW_WIDTH - 1)).toBe("wrap");
    expect(nextFit("menu", needed, 390)).toBe("wrap");
    expect(nextFit("wrap", needed, 768)).toBe("menu");
    expect(nextFit("wrap", needed, 1000)).toBe("compact");
    expect(nextFit("wrap", needed, 1400)).toBe("full");
  });

  it("changes nothing while nothing is measured", () => {
    expect(nextFit("full", { full: 0, compact: 0 }, 800)).toBe("full");
    expect(nextFit("menu", needed, 0)).toBe("menu");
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
    let needed = { full: 1300, compact: 900 };
    let resized = () => {};
    vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockImplementation(() => available);
    vi.spyOn(HTMLElement.prototype, "offsetWidth", "get").mockImplementation(function (this: HTMLElement) {
      return this.textContent === "full" ? needed.full : needed.compact;
    });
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
    available = 768;
    act(() => resized());
    expect(screen.getByText("menu")).toBeInTheDocument();
    needed = { full: 700, compact: 600 };
    view.rerender(<Row name="b" />);
    expect(screen.getByText("full")).toBeInTheDocument();
  });
});
