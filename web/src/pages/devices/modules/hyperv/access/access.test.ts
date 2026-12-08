import { describe, expect, it } from "vitest";
import type { Permission } from "../../../../../api/types";
import { HYPERV_REFUSALS, refusalText } from "../refusals";
import { ACCESS_REFUSALS } from "./refusals";
import {
  BROWSER_CLIPBOARD_OPCODES,
  BROWSER_OPCODES,
  CLOSE_REASONS,
  CONSOLE_PORT,
  LIMITS,
  SESSION_KINDS,
  SUBPROTOCOL_BROWSER,
  VM_STATES_ACCEPTED,
  type RelayOpenParams,
} from "./contract.gen";

describe("the Hyper-V access contract", () => {
  it("joins its refusal sentences to the module's table, and keeps the codes the module already has", () => {
    for (const [code, text] of Object.entries(ACCESS_REFUSALS)) {
      expect(HYPERV_REFUSALS[code]).toBe(text);
      expect(text.endsWith(".")).toBe(true);
    }
    expect(refusalText({ code: "no_host_path", message: "raw" })).toContain("no network connection");
    expect(refusalText({ code: "vm_busy", message: "raw" })).toContain("still working");
    expect(refusalText({ code: "install_failed", message: "raw" })).toContain("Clean up");
    expect(refusalText({ code: "agent_install_running", message: "raw" })).toContain("Cancel it");
    expect(refusalText({ code: "not_a_code", message: "raw" })).toBe("raw");
  });

  it("has a close reason sentence for every close code, with unique application codes", () => {
    const codes = CLOSE_REASONS.map((c) => c.ws).filter((c) => c >= 4000);
    expect(new Set(codes).size).toBe(codes.length);
    for (const c of CLOSE_REASONS) expect(c.text.length).toBeGreaterThan(0);
  });

  it("states what the viewer and the relay share", () => {
    expect(SESSION_KINDS).toEqual(["console", "guest_rdp"]);
    expect(CONSOLE_PORT).toBe(2179);
    expect(SUBPROTOCOL_BROWSER).toBe("easyrmm-guac");
    expect(VM_STATES_ACCEPTED).toEqual(["Running", "RunningCritical", "Paused"]);
    expect(BROWSER_OPCODES).not.toContain("clipboard");
    expect(BROWSER_CLIPBOARD_OPCODES).toContain("clipboard");
    expect(LIMITS.typeTextCharacters).toBe(4000);
  });

  it("types a job's parameters, and knows the console permission", () => {
    const p: RelayOpenParams = { sessionId: "s", kind: "console", vmId: "v", streamUrl: "wss://x", token: "t" };
    expect(p.kind).toBe("console");
    const perm: Permission = "hyperv.console";
    expect(perm).toBe("hyperv.console");
  });
});
