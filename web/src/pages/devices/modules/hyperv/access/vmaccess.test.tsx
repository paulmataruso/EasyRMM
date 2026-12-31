import { describe, expect, it, vi } from "vitest";
import { act, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Permission } from "../../../../../api/types";
import { baseRoutes, installFakeApi, noContent, sessionView } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { VmRow } from "../types";
import { VM_ACTIONS, actionBlock, vmActions } from "../vmRegistry";
import { ACCESS_ACTIONS, accessBlock, rdpBlock } from "./actions";
import { CAPABILITY_RELAY } from "./contract.gen";
import { canEnd, SessionsSection, type AccessSession } from "./SessionsList";
import { OPENING_TEXT, useCountdown } from "./useOpenSession";

// The VM menu's access lines and the sessions list (ADR-0104, WP-A5). The one-click window is in launch.test.tsx. The browser specs in
// e2e-hyperv run the same in a real Chromium; these are the fast ones and carry the permission matrix.

const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const vm = (state: string, extra: Partial<VmRow> = {}): VmRow => ({
  id: G1, name: "web-1", state, generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false,
  biosSerial: "", macs: [], ...extra,
});
const AGENT = { version: "1.0.0-rc.26", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-06T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, powerShell7: null };
const HOST = device("d1", "EASYRMM-HV", { platform: "windows", agent: { ...AGENT, accepts: ["job.pwsh", CAPABILITY_RELAY] } });
const OLD_HOST = device("d1", "EASYRMM-HV", { platform: "windows", agent: { ...AGENT, accepts: ["job.pwsh"] } });

const keys = (state: string, can: (p: Permission) => boolean) => vmActions(vm(state), can, ACCESS_ACTIONS).map((a) => a.key);

describe("the access lines of the VM menu", () => {
  it("offers the console to who holds the remote desktop right and hyperv.console, and the guest session to who holds the first", () => {
    const has = (...ps: string[]) => (p: Permission) => ps.includes(p);
    // Org and Site Administrator hold both; a Technician holds hyperv.console by no default; a viewer holds neither.
    expect(keys("running", has("device.remote_desktop", "hyperv.console"))).toEqual(["console", "guest_rdp", "console_app", "guest_rdp_app"]);
    expect(keys("running", has("device.remote_desktop"))).toEqual(["guest_rdp", "guest_rdp_app"]);
    expect(keys("running", has("hyperv.console"))).toEqual([]);
    expect(keys("running", has("hyperv.view", "hyperv.operate", "hyperv.manage"))).toEqual([]);
    expect(keys("running", () => false)).toEqual([]);
  });

  it("puts the lines in the one registry, after the lifecycle's, at step-up tier", () => {
    // The whole registry after the lifecycle's nine lines, in the merged order: access, install, the guest link, then the packages' own
    // (settings, checkpoints, network, transfer, migrate, replica). A new line must be added here on purpose.
    expect(VM_ACTIONS.map((a) => a.key).slice(9)).toEqual([
      "console", "guest_rdp", "console_app", "guest_rdp_app", "install_agent", "guest_link",
      "settings", "rename", "checkpoint_create", "nic_add", "export", "move_storage", "move", "replicate", "cluster_stop",
    ]);
    expect(ACCESS_ACTIONS.map((a) => a.tier)).toEqual([2, 2, 2, 2]);
    expect(ACCESS_ACTIONS.every((a) => !a.bulk)).toBe(true);
  });

  it("hides them for a VM a half-made creation left, and shows them for every other state", () => {
    const all = () => true;
    expect(vmActions(vm("off", { incomplete: true }), all, ACCESS_ACTIONS)).toEqual([]);
    expect(vmActions(vm("running", { clustered: true }), all, ACCESS_ACTIONS)).toHaveLength(4);
  });

  it("disables them, with the reason, when the VM is not running or paused, or the host's agent is too old", () => {
    const console_ = ACCESS_ACTIONS[0]!;
    for (const state of ["off", "saved", "starting", "stopping", "saving", "resuming"]) {
      expect(actionBlock(console_, vm(state), HOST, false)).toMatch(/Start the virtual machine first/);
    }
    for (const state of ["running", "running_critical", "paused"]) expect(actionBlock(console_, vm(state), HOST, false)).toBeNull();
    expect(actionBlock(console_, vm("running"), OLD_HOST, false)).toMatch(/agent is too old/);
    expect(accessBlock(vm("running"), device("d2", "NOAGENT", { agent: null }))).toMatch(/agent is too old/);
    // Tier 2 is also disabled while the host is offline, with the module's one sentence.
    expect(actionBlock(console_, vm("running"), HOST, true)).toBe("This computer is offline.");
  });

  it("offers Remote Desktop to Windows computers only: a VM linked to a computer that is not one has none to open", () => {
    const link = (platform: string) => ({ guest: { id: "g1", name: "WEB-1", platform } }) as never;
    expect(rdpBlock(vm("running"), HOST, link("linux"))).toBe("Remote Desktop is for Windows computers only.");
    expect(rdpBlock(vm("running"), HOST, link("windows"))).toBeNull();
    // A VM that is not linked to a computer is not known to be anything else.
    expect(rdpBlock(vm("running"), HOST)).toBeNull();
    expect(rdpBlock(vm("off"), HOST, link("windows"))).toMatch(/Start the virtual machine first/);
    // The console is a screen, not remote desktop: it is offered for any VM.
    expect(actionBlock(ACCESS_ACTIONS[0]!, vm("running"), HOST, false, link("linux"))).toBeNull();
    expect(actionBlock(ACCESS_ACTIONS[1]!, vm("running"), HOST, false, link("linux"))).toBe("Remote Desktop is for Windows computers only.");
  });
});

const SESSION = (extra: Partial<AccessSession> = {}): AccessSession => ({
  id: "s1", vmId: G1, vmName: "web-1", kind: "console", state: "open", operator: "bob@example.com", mine: false, guestAddress: null, guestPort: null,
  createdAt: "2026-12-06T09:00:00Z", openedAt: "2026-12-06T09:00:05Z", closedAt: null, closeReason: null, endsAt: "2026-12-06T17:00:00Z", ...extra,
});

describe("the sessions list", () => {
  const render = (sessions: AccessSession[], permissions: Permission[]) => {
    const api = installFakeApi({ ...baseRoutes(sessionView({ isSuperAdmin: false, permissions, globalPermissions: permissions })), "DELETE /hyperv/hosts/d1/sessions/:id": noContent });
    renderWithProviders(<SessionsSection device={HOST} sessions={sessions} />);
    return api;
  };

  it("decides who may end a session: its opener, or a person who manages the host, and never one that has ended", () => {
    expect(canEnd({ mine: true, state: "open" }, false)).toBe(true);
    expect(canEnd({ mine: false, state: "open" }, false)).toBe(false);
    expect(canEnd({ mine: false, state: "pending" }, true)).toBe(true);
    expect(canEnd({ mine: true, state: "closed" }, true)).toBe(false);
  });

  it("shows who, which VM, the kind and the guest address, and ends a session for a manager", async () => {
    const api = render([SESSION(), SESSION({ id: "s2", kind: "guest_rdp", guestAddress: "10.77.0.11", guestPort: 3390, operator: "carol@example.com" })], ["hyperv.view", "hyperv.manage"]);
    expect(await screen.findByText("bob@example.com")).toBeInTheDocument();
    expect(screen.getByText("Hyper-V VM Console")).toBeInTheDocument();
    expect(screen.getByText("Hyper-V Guest RDP")).toBeInTheDocument();
    expect(screen.getByText("10.77.0.11:3390")).toBeInTheDocument();
    await userEvent.click(await screen.findByRole("button", { name: "End the hyper-v vm console of web-1 by bob@example.com" }));
    await waitFor(() => expect(api.callsTo("DELETE /hyperv/hosts/d1/sessions/:id")).toHaveLength(1));
    expect(api.call("DELETE /hyperv/hosts/d1/sessions/:id").path).toBe("/hyperv/hosts/d1/sessions/s1");
  });

  it("offers End for the person's own session and not for another's when they do not manage the host", async () => {
    render([SESSION({ id: "mine", mine: true, operator: "alex@example.com" }), SESSION()], ["hyperv.view"]);
    expect(await screen.findByText("alex@example.com")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /^End the hyper-v vm console of web-1 by alex@example.com/ })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /by bob@example.com/ })).toBeNull();
  });

  it("shows an ended session with the reason and no End", async () => {
    render([SESSION({ state: "closed", closedAt: "2026-12-06T09:30:00Z", closeReason: "device_moved", mine: true })], ["hyperv.view", "hyperv.manage"]);
    expect(await screen.findAllByText(/moved to another organization/)).not.toHaveLength(0);
    expect(screen.queryByRole("button", { name: /^End/ })).toBeNull();
  });
});

describe("the open's wait", () => {
  it("counts a window down from when it first shows", async () => {
    vi.useFakeTimers();
    let seen = -1;
    function Probe() {
      seen = useCountdown(5);
      return null;
    }
    renderWithProviders(<Probe />);
    expect(seen).toBe(5);
    await act(async () => {
      vi.advanceTimersByTime(3_000);
    });
    expect(seen).toBe(2);
    await act(async () => {
      vi.advanceTimersByTime(10_000);
    });
    expect(seen).toBe(0);
    vi.useRealTimers();
    expect(OPENING_TEXT).toBe("Connecting through the host… this can take up to 15 seconds");
  });
});
