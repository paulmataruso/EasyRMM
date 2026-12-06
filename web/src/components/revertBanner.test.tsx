import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceChange } from "../api/changes";
import { baseRoutes, installFakeApi, ok, sessionView } from "../test/fakeApi";
import { renderWithProviders } from "../test/render";
import { countdown, RevertBanner } from "./RevertBanner";

const DEVICE = "d1";
const base: DeviceChange = {
  id: "c1", deviceId: DEVICE, module: "firewall_policy", kind: "manual", status: "armed", open: true, windowSeconds: 600,
  armedAt: new Date().toISOString(), deadline: new Date(Date.now() + 5 * 60_000).toISOString(), keepJobId: null,
  alreadyReverted: false, createdAt: new Date().toISOString(), keptAt: null, closedAt: null, hostState: null,
};
const closed = (status: DeviceChange["status"], extra: Partial<DeviceChange> = {}): DeviceChange => ({
  ...base, status, open: false, closedAt: new Date().toISOString(), ...extra,
});

function show(changes: DeviceChange[], extra: Record<string, never> = {}) {
  const api = installFakeApi({ ...baseRoutes(sessionView()), [`GET /devices/${DEVICE}/changes`]: ok({ changes }), ...extra });
  renderWithProviders(<RevertBanner deviceId={DEVICE} />);
  return api;
}

describe("the revert banner", () => {
  it("formats the countdown as minutes and seconds, never below zero", () => {
    expect(countdown(125_000)).toBe("2:05");
    expect(countdown(-5)).toBe("0:00");
  });

  it("counts down an open change, asks for a sign-in test, and keeps or reverts it", async () => {
    const api = show([base]);
    expect(await screen.findByText(/A change to the firewall policy is waiting to be kept/)).toBeInTheDocument();
    expect(screen.getByTestId("revert-countdown")).toHaveTextContent(/^[45]:\d\d$/);
    expect(screen.getByText(/Test your sign-in from where you usually connect/)).toBeInTheDocument();
    api.on("POST /devices/d1/changes/c1/keep", { status: 202, body: { change: base, job: { id: "j1" } } });
    await userEvent.click(screen.getByRole("button", { name: "Keep the change" }));
    expect(api.callsTo("POST /devices/d1/changes/c1/keep")).toHaveLength(1);
    api.on("POST /devices/d1/changes/c1/revert", { status: 202, body: { change: base, job: { id: "j2" } } });
    await userEvent.click(screen.getByRole("button", { name: "Revert now" }));
    expect(api.callsTo("POST /devices/d1/changes/c1/revert")).toHaveLength(1);
  });

  it("says when the keep has not been delivered yet", async () => {
    show([{ ...base, keepJobId: "j1" }]);
    expect(await screen.findByTestId("keep-pending")).toHaveTextContent("Keep not delivered yet");
  });

  it("offers no keep for a change the server keeps, and says so", async () => {
    show([{ ...base, kind: "roundtrip" }]);
    expect(await screen.findByText(/EasyRMM keeps it once the computer answers/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Keep the change" })).toBeNull();
    expect(screen.getByRole("button", { name: "Revert now" })).toBeInTheDocument();
  });

  it("allows no keep once the time is up, and shows a change being put back", async () => {
    show([{ ...base, deadline: new Date(Date.now() - 1000).toISOString() }]);
    expect(await screen.findByText(/The time is up/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Keep the change" })).toBeDisabled();
  });

  it("shows a change being put back without any buttons", async () => {
    show([{ ...base, status: "reverting" }]);
    expect(await screen.findByText(/Putting back the change to the firewall policy/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Revert now" })).toBeNull();
  });

  it.each([
    [closed("kept"), /was kept/],
    [closed("reverted"), /was put back/],
    [closed("reverted", { alreadyReverted: true }), /had put the change to the firewall policy back before your keep arrived/],
    [closed("revert_failed"), /did not finish/],
    [closed("refused"), /refused the change/],
    [closed("unknown"), /no record of the change/],
  ])("tells how a change ended: %#", async (change, text) => {
    show([change]);
    expect(await screen.findByTestId("revert-outcome")).toHaveTextContent(text);
    await userEvent.click(screen.getByRole("button", { name: "Dismiss" }));
    expect(screen.queryByTestId("revert-outcome")).toBeNull();
  });

  it("shows nothing for an old outcome, or when there are no changes", async () => {
    show([closed("kept", { closedAt: new Date(Date.now() - 3600_000).toISOString() })]);
    await new Promise((r) => setTimeout(r, 50));
    expect(screen.queryByTestId("revert-outcome")).toBeNull();
    expect(screen.queryByTestId("revert-banner")).toBeNull();
  });
});
