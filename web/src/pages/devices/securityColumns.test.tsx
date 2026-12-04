import { afterEach, describe, expect, it } from "vitest";
import { cleanup, render, screen } from "@testing-library/react";
import { BackupCell, ComplianceCell, DefenderCell } from "./SecurityColumns";

// The Devices list's compliance, Defender and backup cells (ADR-0078, 0074, 0077): one word each, a dash where nothing is stored.

describe("the security columns' cells", () => {
  afterEach(cleanup);

  it("show a dash where nothing is stored", () => {
    render(
      <>
        <ComplianceCell device={{ compliance: null }} />
        <DefenderCell device={{ defender: null }} />
        <BackupCell device={{ backup: null }} />
      </>,
    );
    expect(screen.getAllByText("—")).toHaveLength(3);
  });

  it("say what is not met and what is fine", () => {
    render(
      <>
        <ComplianceCell device={{ compliance: { failing: 3, total: 40, checkedAt: "2026-11-01T10:00:00Z" } }} />
        <DefenderCell device={{ defender: "off" }} />
        <BackupCell device={{ backup: "overdue" }} />
      </>,
    );
    expect(screen.getByText("3 not meeting")).toBeInTheDocument();
    expect(screen.getByText("Protection off")).toBeInTheDocument();
    expect(screen.getByText("Overdue")).toBeInTheDocument();
    cleanup();
    render(<ComplianceCell device={{ compliance: { failing: 0, total: 40, checkedAt: "2026-11-01T10:00:00Z" } }} />);
    expect(screen.getByText("Meets")).toBeInTheDocument();
  });
});
