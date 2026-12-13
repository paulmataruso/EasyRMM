import { describe, expect, it } from "vitest";
import { kindName } from "./alertText";

describe("kindName", () => {
  it("names a policy kind, a module event and falls back to the kind", () => {
    expect(kindName("agent_silent")).toBe("EasyRMM agent silent");
    expect(kindName("ca_backup_overdue")).toBe("CA backup overdue");
    expect(kindName("ca_backup_password_shown")).toBe("CA backup password shown");
    expect(kindName("task_failed")).toBe("Scheduled task failed");
    expect(kindName("ntp_clock_drift")).toBe("Clock drift");
    expect(kindName("something_new")).toBe("something_new");
  });
});
