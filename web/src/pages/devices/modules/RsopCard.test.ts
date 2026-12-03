import { describe, expect, it } from "vitest";
import { gpoOutcome, type RsopGPO } from "./RsopCard";

const base: RsopGPO = {
  name: "Baseline", id: "{1}", link: "example.test/Servers", applied: 2, linkOrder: 1, linkEnabled: true, enforced: false, valid: true,
  filterAllowed: true, accessDenied: false, versionDirectory: 3, versionSysvol: 3,
};

describe("the result of a GPO for a computer", () => {
  it("says it applied", () => expect(gpoOutcome(base)).toEqual({ text: "Applied", tone: "ok" }));
  it("says why one did not", () => {
    expect(gpoOutcome({ ...base, filterAllowed: false }).text).toMatch(/filter/);
    expect(gpoOutcome({ ...base, accessDenied: true }).tone).toBe("danger");
    expect(gpoOutcome({ ...base, valid: false }).text).toMatch(/could not be read/);
    expect(gpoOutcome({ ...base, linkEnabled: false }).text).toMatch(/link is disabled/);
  });
});
