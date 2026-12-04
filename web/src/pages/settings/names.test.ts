import { describe, expect, it } from "vitest";
import { openMove, redirectSummary, remoteSummary, removalSummary, targets, type NameMove, type NamesStatus } from "./NamesPage";

const A = "https://a.example.test";
const B = "https://b.example.test";
const move = (id: string, from: string, to: string, back?: string): NameMove => ({
  id,
  generation: 1,
  from: { console: from },
  to: { console: to },
  startedAt: "2026-11-26T10:00:00Z",
  via: "console",
  movedBackAt: back,
});

describe("Settings > Names helpers", () => {
  it("finds the last move that was not moved back", () => {
    expect(openMove([])).toBeUndefined();
    const m = [move("1", A, B, "2026-11-27T10:00:00Z"), move("2", A, B)];
    expect(openMove(m)?.id).toBe("2");
    expect(openMove([m[0]!])).toBeUndefined();
  });

  it("offers every known address but the primary", () => {
    const s: NamesStatus = {
      primary: { console: B },
      moves: [move("1", A, B)],
      generation: 1,
      addresses: [A, B, "https://c.example.test"],
      devices: { moved: 1, total: 2 },
      remote: { state: "idle" },
      failures: [],
      redirect: { state: "idle", blockers: [] },
      removal: { state: "idle", reasons: [], devices: [], names: [] },
      start: { blockers: [], devices: [], total: 0 },
      env: { state: "match", console: "https://rmm.example.test", lines: [], servers: [] },
      serverId: "s1",
    };
    expect(targets(s).sort()).toEqual([A, "https://c.example.test"]);
  });

  it("says what step 2 will do", () => {
    expect(remoteSummary({ state: "off" })).toMatch(/not turned on/);
    expect(remoteSummary({ state: "idle" })).toMatch(/step 1/);
    expect(remoteSummary({ state: "no_name" })).toMatch(/no remote access address/);
    expect(remoteSummary({ state: "ready", name: "https://mesh.example.test" })).toBe("Remote access will move to https://mesh.example.test.");
    expect(remoteSummary({ state: "done", name: "https://mesh.example.test" })).toBe("Remote access is on https://mesh.example.test.");
  });

  it("says what step 4 will do", () => {
    expect(redirectSummary({ state: "idle", blockers: [] }, B)).toMatch(/step 1/);
    expect(redirectSummary({ state: "ready", blockers: [] }, B)).toContain("sent to https://b.example.test");
    expect(redirectSummary({ state: "done", blockers: [] }, B)).toContain("sends browsers to https://b.example.test");
  });

  it("says what step 5 will do", () => {
    expect(removalSummary({ state: "idle", reasons: [], devices: [], names: [] })).toMatch(/step 4/);
    expect(removalSummary({ state: "ready", reasons: [], devices: [], names: [A] })).toBe(`${A} will stop being served.`);
    expect(removalSummary({ state: "ready", reasons: [], devices: [], names: [] })).toMatch(/IP addresses stay/);
    expect(removalSummary({ state: "done", reasons: [], devices: [], names: [] })).toMatch(/finished/);
  });
});
