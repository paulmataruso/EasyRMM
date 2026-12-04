import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { RestartPlan } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { renderWithProviders } from "../../test/render";
import { ForceRestartDialog } from "./ForceRestartDialog";

// A restart outside the patch policy (ADR-0030, amended 2026-12-03): a reason, a tick, a countdown, servers by name.

const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "patch.view", "patch.manage", "patch.force_restart"] });
const PLAN: RestartPlan = {
  devices: [
    { deviceId: "d1", deviceName: "WEB-01", restart: true, server: false, online: true },
    { deviceId: "d4", deviceName: "DC-01", restart: true, server: true, online: true },
  ],
};
const TWO = [
  { id: "d1", name: "WEB-01" },
  { id: "d4", name: "DC-01" },
];

describe("force restart", () => {
  it("plans as always, needs a reason and a tick, and names the servers it restarts", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      "POST /patching/restart/plan": ok(PLAN),
      "POST /patching/restart/force": ok({ succeeded: 2, failed: 0, results: [] }),
    });
    renderWithProviders(<ForceRestartDialog open onClose={() => {}} devices={TWO} />);
    const dialog = await screen.findByRole("dialog", { name: "Restart 2 devices now?" });
    expect(server.call("POST /patching/restart/plan").body).toEqual({ deviceIds: ["d1", "d4"], condition: "Always" });
    await within(dialog).findByText("People signed in are warned");

    const go = within(dialog).getByRole("button", { name: /^Restart 1 device now$/ });
    expect(go).toBeDisabled();
    await user.click(within(dialog).getByRole("checkbox", { name: /DC-01/ }));
    const both = within(dialog).getByRole("button", { name: "Restart 2 devices now" });
    expect(both).toBeDisabled();
    await user.type(within(dialog).getByRole("textbox", { name: /Why/ }), "A hung service");
    expect(both).toBeDisabled();
    await user.click(within(dialog).getByRole("checkbox", { name: /I confirm/ }));
    await user.click(both);

    await waitFor(() => expect(server.callsTo("POST /patching/restart/force")).toHaveLength(1));
    expect(server.call("POST /patching/restart/force").body).toEqual({
      deviceIds: ["d1", "d4"],
      confirmServers: ["d4"],
      countdownMinutes: 5,
      reason: "A hung service",
      confirm: true,
    });
  });
});
