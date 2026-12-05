import { afterEach, describe, expect, it } from "vitest";
import { clampWidth, isRail, keyWidth, loadWidth, MAX_WIDTH, MIN_WIDTH, RAIL_BELOW, RAIL_WIDTH, STEP, storeWidth, WIDTH_KEY } from "./resize";

afterEach(() => localStorage.clear());

describe("clampWidth", () => {
  it("keeps a width inside the limits", () => {
    expect(clampWidth(300)).toBe(300);
    expect(clampWidth(MIN_WIDTH)).toBe(MIN_WIDTH);
    expect(clampWidth(MAX_WIDTH)).toBe(MAX_WIDTH);
  });
  it("raises a width between the rail threshold and the minimum, and cuts a wide one", () => {
    expect(clampWidth(RAIL_BELOW)).toBe(MIN_WIDTH);
    expect(clampWidth(200)).toBe(MIN_WIDTH);
    expect(clampWidth(900)).toBe(MAX_WIDTH);
  });
  it("snaps to the rail below the threshold", () => {
    expect(clampWidth(RAIL_BELOW - 1)).toBe(RAIL_WIDTH);
    expect(clampWidth(0)).toBe(RAIL_WIDTH);
    expect(clampWidth(-5)).toBe(RAIL_WIDTH);
  });
  it("falls back to the minimum for a value that is not a number", () => {
    expect(clampWidth(Number.NaN)).toBe(MIN_WIDTH);
  });
});

describe("isRail", () => {
  it("is true only for the rail width", () => {
    expect(isRail(RAIL_WIDTH)).toBe(true);
    expect(isRail(MIN_WIDTH)).toBe(false);
    expect(isRail(null)).toBe(false);
  });
});

describe("storage", () => {
  it("restores what was stored, clamped", () => {
    storeWidth(333);
    expect(localStorage.getItem(WIDTH_KEY)).toBe("333");
    expect(loadWidth()).toBe(333);
    localStorage.setItem(WIDTH_KEY, "9999");
    expect(loadWidth()).toBe(MAX_WIDTH);
  });
  it("is automatic when nothing, or junk, is stored", () => {
    expect(loadWidth()).toBeNull();
    localStorage.setItem(WIDTH_KEY, "wide");
    expect(loadWidth()).toBeNull();
  });
  it("resets with null", () => {
    storeWidth(300);
    storeWidth(null);
    expect(localStorage.getItem(WIDTH_KEY)).toBeNull();
    expect(loadWidth()).toBeNull();
  });
  it("stores the rail", () => {
    storeWidth(10);
    expect(loadWidth()).toBe(RAIL_WIDTH);
  });
});

describe("keyWidth", () => {
  it("steps with the arrows", () => {
    expect(keyWidth("ArrowRight", 300)).toBe(300 + STEP);
    expect(keyWidth("ArrowLeft", 300)).toBe(300 - STEP);
  });
  it("stops at the maximum and goes from the minimum to the rail and back", () => {
    expect(keyWidth("ArrowRight", MAX_WIDTH)).toBe(MAX_WIDTH);
    expect(keyWidth("ArrowLeft", MIN_WIDTH)).toBe(RAIL_WIDTH);
    expect(keyWidth("ArrowLeft", RAIL_WIDTH)).toBe(RAIL_WIDTH);
    expect(keyWidth("ArrowRight", RAIL_WIDTH)).toBe(MIN_WIDTH);
    expect(keyWidth("ArrowLeft", MIN_WIDTH + 5)).toBe(MIN_WIDTH);
  });
  it("goes to the ends with Home and End, resets with Enter, ignores other keys", () => {
    expect(keyWidth("Home", 300)).toBe(RAIL_WIDTH);
    expect(keyWidth("End", 300)).toBe(MAX_WIDTH);
    expect(keyWidth("Enter", 300)).toBe("reset");
    expect(keyWidth("a", 300)).toBeUndefined();
  });
});
