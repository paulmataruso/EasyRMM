import { fireEvent, render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import { MAX_WIDTH, MIN_WIDTH, RAIL_WIDTH } from "../nav/resize";
import { SidebarResizer } from "./SidebarResizer";

function setup(width = 300) {
  const onChange = vi.fn();
  const onReset = vi.fn();
  render(
    <aside>
      <SidebarResizer current={() => width} onChange={onChange} onReset={onReset} />
    </aside>,
  );
  return { onChange, onReset, handle: screen.getByRole("separator") };
}

describe("SidebarResizer", () => {
  it("is a vertical separator with a range", () => {
    const { handle } = setup();
    expect(handle).toHaveAttribute("aria-orientation", "vertical");
    expect(handle).toHaveAttribute("aria-valuemin", String(RAIL_WIDTH));
    expect(handle).toHaveAttribute("aria-valuemax", String(MAX_WIDTH));
    expect(handle).toHaveAttribute("tabindex", "0");
  });

  it("reports the width on focus and after a key", () => {
    const { handle } = setup(300);
    fireEvent.focus(handle);
    expect(handle).toHaveAttribute("aria-valuenow", "300");
    fireEvent.keyDown(handle, { key: "ArrowRight" });
    expect(handle).toHaveAttribute("aria-valuenow", "316");
  });

  it("changes the width with the arrows, Home and End", () => {
    const { handle, onChange } = setup(300);
    fireEvent.keyDown(handle, { key: "ArrowRight" });
    expect(onChange).toHaveBeenLastCalledWith(316);
    fireEvent.keyDown(handle, { key: "ArrowLeft" });
    expect(onChange).toHaveBeenLastCalledWith(284);
    fireEvent.keyDown(handle, { key: "Home" });
    expect(onChange).toHaveBeenLastCalledWith(RAIL_WIDTH);
    fireEvent.keyDown(handle, { key: "End" });
    expect(onChange).toHaveBeenLastCalledWith(MAX_WIDTH);
  });

  it("goes from the minimum to the rail with the left arrow", () => {
    const { handle, onChange } = setup(MIN_WIDTH);
    fireEvent.keyDown(handle, { key: "ArrowLeft" });
    expect(onChange).toHaveBeenLastCalledWith(RAIL_WIDTH);
  });

  it("resets with Enter and with a double click, and leaves other keys alone", () => {
    const { handle, onChange, onReset } = setup();
    fireEvent.keyDown(handle, { key: "Enter" });
    expect(onReset).toHaveBeenCalledTimes(1);
    fireEvent.doubleClick(handle);
    expect(onReset).toHaveBeenCalledTimes(2);
    fireEvent.keyDown(handle, { key: "a" });
    expect(onChange).not.toHaveBeenCalled();
  });
});
