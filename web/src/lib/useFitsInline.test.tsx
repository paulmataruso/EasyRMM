import { afterEach, describe, expect, it, vi } from "vitest";
import { act, render, screen } from "@testing-library/react";
import { FIT_SLACK, nextFit, useFitsInline } from "./useFitsInline";

describe("how the actions fit", () => {
  const needed = { full: 1300, compact: 900, menu: 750, menuAll: 660, icons: 320 };

  it("takes the widest of the five forms that fits", () => {
    for (const [available, fit] of [[1300, "full"], [1299, "compact"], [900, "compact"], [899, "menu"], [750, "menu"], [749, "menuAll"], [660, "menuAll"], [659, "icons"], [328, "icons"], [100, "icons"]] as const) {
      expect(nextFit("full", needed, available)).toBe(fit);
    }
  });

  it("shows a form whose width is not known yet, to measure it", () => {
    expect(nextFit("full", { full: 1300 }, 400)).toBe("compact");
    expect(nextFit("compact", { full: 1300, compact: 900 }, 400)).toBe("menu");
    expect(nextFit("menu", { full: 1300, compact: 900, menu: 750 }, 400)).toBe("menuAll");
    expect(nextFit("menuAll", { full: 1300, compact: 900, menu: 750, menuAll: 660 }, 400)).toBe("icons");
  });

  it("asks for some room to spare before going back to a wider form", () => {
    const wider = [["compact", "full", 1300], ["menu", "compact", 900], ["menuAll", "menu", 750], ["icons", "menuAll", 660]] as const;
    for (const [current, back, width] of wider) {
      expect(nextFit(current, needed, width + FIT_SLACK - 1)).toBe(current);
      expect(nextFit(current, needed, width + FIT_SLACK)).toBe(back);
    }
    expect(nextFit("icons", needed, 1400)).toBe("full");
  });

  it("changes nothing while nothing is measured", () => {
    expect(nextFit("full", {}, 800)).toBe("full");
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
    let needed = { full: 1300, compact: 900, menu: 700 };
    let resized = () => {};
    vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockImplementation(() => available);
    vi.spyOn(HTMLElement.prototype, "offsetWidth", "get").mockImplementation(function (this: HTMLElement) {
      return needed[this.textContent as keyof typeof needed];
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
    needed = { full: 700, compact: 600, menu: 500 };
    view.rerender(<Row name="b" />);
    expect(screen.getByText("full")).toBeInTheDocument();
  });
});
