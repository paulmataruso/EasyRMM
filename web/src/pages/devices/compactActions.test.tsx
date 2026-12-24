import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import { CompactableButton } from "../../components/ui";
import { device } from "../../test/fixtures";
import { renderWithProviders } from "../../test/render";
import { RemoveDeviceButton } from "./deviceRemoval";
import { RepairButton } from "./remoteRepair";
import { RestartAgentButton } from "./restartAgent";

// The device header's management actions give up their labels where space is short; Remove keeps its own and is red.

const DEVICE = device("d1", "FRONT-DESK", { canReconnectRemote: true, canRestartAgent: true, canRemove: true, online: true });

describe("compact header actions", () => {
  it("are icons named by their labels", () => {
    renderWithProviders(
      <>
        <RepairButton device={DEVICE} compact />
        <RestartAgentButton device={DEVICE} compact />
        <CompactableButton compact label="Run script" title="The device is offline." icon={<svg />} />
      </>,
    );
    for (const [name, tooltip] of [["Repair", "Repair"], ["Restart agent…", "Restart agent…"], ["Run script", "Run script: The device is offline."]] as const) {
      const button = screen.getByRole("button", { name });
      expect(button).toHaveAttribute("aria-label", name);
      expect(button).toHaveAttribute("title", tooltip);
      expect(button).toHaveTextContent("");
    }
  });

  it("keep their labels otherwise", () => {
    renderWithProviders(<RepairButton device={DEVICE} />);
    expect(screen.getByRole("button", { name: "Repair" })).toHaveTextContent("Repair");
  });

  it("leave Remove labelled, in the danger style", () => {
    renderWithProviders(<RemoveDeviceButton device={DEVICE} />);
    const remove = screen.getByRole("button", { name: "Remove" });
    expect(remove).toHaveTextContent("Remove");
    expect(remove).toHaveClass("bg-danger");
  });
});
