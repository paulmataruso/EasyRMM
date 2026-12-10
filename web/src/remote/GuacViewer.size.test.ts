import { describe, expect, it } from "vitest";
import { remoteSize } from "./guac/GuacViewer";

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
