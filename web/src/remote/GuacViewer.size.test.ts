import { describe, expect, it } from "vitest";
import { fitScale, remoteSize } from "./guac/GuacViewer";

describe("remoteSize", () => {
  it("rounds down to multiples of 4", () => {
    expect(remoteSize(1283, 722)).toEqual({ width: 1280, height: 720 });
  });
  it("is null for a window that is too small or hidden", () => {
    expect(remoteSize(0, 0)).toBeNull();
    expect(remoteSize(300, 900)).toBeNull();
  });
  it("caps at 8192", () => {
    expect(remoteSize(9000, 9000)).toEqual({ width: 8192, height: 8192 });
  });
});

describe("fitScale", () => {
  it("fits a 4:3 console into a wide window by its height, so the display is narrower than the window and is centred", () => {
    // 1024x768 in 1600x900: the height decides (900/768), the width of the display is 1371 of the 1600, not left-aligned.
    expect(fitScale(1600, 900, 1024, 768)).toBeCloseTo(900 / 768, 5);
  });
  it("fits a display wider than the window by its width", () => {
    expect(fitScale(800, 600, 1600, 900)).toBeCloseTo(0.5, 5);
  });
  it("fills the window exactly when the display has the window's shape (the enhanced session)", () => {
    expect(fitScale(1600, 900, 1600, 900)).toBe(1);
  });
  it("never blows a small display up past 4 times", () => {
    expect(fitScale(4000, 4000, 100, 100)).toBe(4);
  });
  it("shows a display or window with no size at 100%", () => {
    expect(fitScale(0, 0, 1024, 768)).toBe(1);
    expect(fitScale(800, 600, 0, 0)).toBe(1);
  });
});
