import { describe, expect, it } from "vitest";
import { openMove, targets, type NameMove, type NamesStatus } from "./NamesPage";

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
    };
    expect(targets(s).sort()).toEqual([A, "https://c.example.test"]);
  });
});
