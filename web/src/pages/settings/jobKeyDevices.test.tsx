import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceJobKey, JobKeyDevices, JobKeyStatus } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// The devices' states on Settings > Job key, and the re-pin helper on a device's page (ADR-0057, Console).

const SUPER = sessionView();
const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };

const STATUS: JobKeyStatus = {
  floor: 1,
  keys: [{ generation: 1, fingerprint: "1a2b 3c4d", reason: "initial", createdAt: "2026-10-01T09:00:00Z", held: true }],
  servers: [],
  deviceStates: [
    { state: "current", devices: 40, offline: 3 },
    { state: "moving", devices: 2, offline: 0 },
    { state: "older", devices: 5, offline: 5 },
    { state: "needs_repin", devices: 1, offline: 0 },
    { state: "unknown", devices: 0, offline: 0 },
    { state: "not_reporting", devices: 4, offline: 4 },
    { state: "cannot_follow", devices: 1, offline: 1 },
  ],
};

const REPIN_LIST: JobKeyDevices = {
  counts: STATUS.deviceStates!,
  devices: [{ id: "d9", name: "FRONT-DESK", organization: "Northwind Traders", state: "needs_repin", online: false, lastSeenAt: "2026-11-01T10:00:00Z", generations: [7] }],
};

describe("The devices' states on the job key page", () => {
  it("counts devices by state and lists those of the state chosen", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(SUPER),
      ...unreportedRoutes(),
      "GET /settings/job-key": ok(STATUS),
      "GET /settings/job-key/devices": ok(REPIN_LIST),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/settings?tab=job-key");
    const states = await screen.findByRole("list", { name: "Devices by state" });
    expect(within(states).getByRole("button", { name: /Current\s*40\s*3 offline/ })).toBeInTheDocument();
    expect(within(states).getByRole("button", { name: /On an older key\s*5\s*5 offline/ })).toBeInTheDocument();
    expect(within(states).getByRole("button", { name: /Cannot follow\s*1\s*1 offline/ })).toBeInTheDocument();
    await user.click(within(states).getByRole("button", { name: /Needs re-pinning/ }));
    const row = await screen.findByRole("link", { name: "FRONT-DESK" });
    expect(row).toHaveAttribute("href", "/devices/d9");
    expect(screen.getByText(/Offline, seen/)).toBeInTheDocument();
    expect(server.call("GET /settings/job-key/devices").query.get("state")).toBe("needs_repin");
    // Choosing it again closes the list.
    await user.click(within(states).getByRole("button", { name: /Needs re-pinning/ }));
    expect(screen.queryByRole("link", { name: "FRONT-DESK" })).not.toBeInTheDocument();
  });
});

describe("The re-pin helper on a device's page", () => {
  const needs: DeviceJobKey = {
    state: "needs_repin",
    needed: true,
    generation: 3,
    fingerprint: "ab12 cd34",
    command: "sudo easyrmm-agent trust-key 3:AAAA --force",
    force: true,
    unknownKeys: ["ffff"],
    reasons: ["The agent trusts no key this server can sign with, so it refuses every job."],
    platform: "linux",
    online: true,
    canTerminal: true,
    siteId: "s1",
  };
  const routes = (key: DeviceJobKey) =>
    ({
      ...baseRoutes(SUPER),
      ...unreportedRoutes(),
      "GET /devices/:id": ok(device("d1", "DB-01", { platform: "linux", agent: AGENT })),
      "GET /devices/:id/job-key": ok(key),
      "GET /audit": ok({ items: [], nextCursor: null }),
    }) as Parameters<typeof installFakeApi>[0];

  it("shows the command, the reasons and a terminal for a device that needs re-pinning", async () => {
    installFakeApi(routes(needs));
    renderApp("/devices/d1");
    expect(await screen.findByText("Needs re-pinning")).toBeInTheDocument();
    expect(screen.getByText(/refuses every job/)).toBeInTheDocument();
    expect(screen.getByText("sudo easyrmm-agent trust-key 3:AAAA --force")).toBeInTheDocument();
    expect(screen.getByText(/which is why it says --force/)).toBeInTheDocument();
  });

  it("shows nothing for a device that has its key", async () => {
    installFakeApi(routes({ ...needs, state: "current", needed: false, command: "", reasons: [] }));
    renderApp("/devices/d1");
    await screen.findByRole("tab", { name: "Overview" });
    expect(screen.queryByText("Needs re-pinning")).not.toBeInTheDocument();
    expect(screen.queryByText(/trust-key/)).not.toBeInTheDocument();
  });
});
