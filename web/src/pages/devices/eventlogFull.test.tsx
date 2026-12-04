import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import { render } from "@testing-library/react";
import { fillOf, nearFullText, policyText } from "./eventlog/eventlogText";
import { ManageChannel } from "./eventlog/ManageChannel";
import { device } from "../../test/fixtures";

// The 80% notice, the free space and the Group Policy owner of a log's settings (ADR-0068).

const MIB = 1 << 20;

describe("how full a log is", () => {
  it("knows nothing without both sizes", () => {
    expect(fillOf({ size: 5 })).toBeUndefined();
    expect(fillOf({ maxSize: 5 })).toBeUndefined();
    expect(nearFullText({ size: 5 })).toBe("");
  });

  it("says nothing under 80% and something at 80%", () => {
    expect(nearFullText({ size: 79 * MIB, maxSize: 100 * MIB })).toBe("");
    expect(nearFullText({ size: 80 * MIB, maxSize: 100 * MIB })).toContain("80% full");
  });

  it("says what a full log does by its mode", () => {
    const at = { size: 90 * MIB, maxSize: 100 * MIB };
    expect(nearFullText({ ...at, retention: false })).toContain("oldest events are replaced");
    expect(nearFullText({ ...at, retention: true, autoBackup: true })).toContain("saved to a file");
    expect(nearFullText({ ...at, retention: true, autoBackup: false })).toContain("records nothing more");
  });

  it("names the settings Group Policy sets", () => {
    expect(policyText(undefined)).toBe("");
    expect(policyText(["maxSize", "autoBackup"])).toBe("maximum size, archiving");
  });
});

describe("the log's card", () => {
  const pc = device("d1", "PC-12", { platform: "windows" });

  it("shows the notice, the free space and the policy owner", () => {
    render(
      <ManageChannel
        device={pc}
        channel={{ name: "Application", type: "admin", enabled: true, size: 90 * MIB, maxSize: 100 * MIB, retention: false, policy: ["maxSize"] }}
        crash={{ value: 0, set: true, free: 3 * 1024 ** 3 }}
        onChanged={() => undefined}
      />,
    );
    expect(screen.getByText(/90% full/)).toBeTruthy();
    expect(screen.getByLabelText("Log use").textContent).toContain("3.0 GiB is free");
    expect(screen.getByText(/Group Policy sets this log's maximum size/)).toBeTruthy();
  });

  it("shows none of them for a quiet log", () => {
    render(<ManageChannel device={pc} channel={{ name: "Application", type: "admin", enabled: true, maxSize: 100 * MIB }} onChanged={() => undefined} />);
    expect(screen.queryByText(/nearly full/)).toBeNull();
    expect(screen.queryByText(/Group Policy/)).toBeNull();
    expect(screen.queryByLabelText("Log use")).toBeNull();
  });
});
