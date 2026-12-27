import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { Overview } from "../core/Overview";
import type { HvStatus } from "../types";

// The Overview's two WP-H buttons (ADR-0099 section 4): who sees them, offline, and the restart notice after a NUMA change.

const STATUS: HvStatus = {
  serviceState: "running", tools: "present", toolsFeature: "installed", supported: true, osBuild: 26100, hypervisorPresent: true, serverCore: false,
  cluster: { node: false, name: "" },
  host: {
    logicalProcessors: 4, memoryBytes: 12e9, memoryFreeBytes: 9e9, vmPath: "C:\\VMs", vhdPath: "C:\\Disks", numaSpanning: true, enhancedSession: false, defaultVersion: "12.0",
    migration: { enabled: false, authentication: "cred_ssp", performance: "compression", maxMigrations: 2, maxStorageMigrations: 2, networks: [] },
  },
  replicaServer: null, counts: { total: 1, running: 1 }, volumes: [],
};
const TRUST = { domainMember: true, domainController: false, domain: "contoso.test", computerName: "HV-HOST", computerSid: "S-1-5-21-1-2-3-1001", members: [], grants: [], ended: [], smbInbound: false, listenerRule: true, smbEncryption: false };
const HOST = device("d1", "HV-HOST", { platform: "windows" });
const MANAGER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view", "hyperv.manage"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view"] });

function show(session: ReturnType<typeof sessionView>, opts: { offline?: boolean; restartNeeded?: boolean } = {}) {
  const api = installFakeApi({
    ...baseRoutes(session),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
      ok({ action: req.params.action, takenAt: "2026-12-05T10:00:00Z", stale: false, data: req.params.action === "hyperv.status" ? STATUS : req.params.action === "hyperv.host_trust_status" ? TRUST : { total: 1, truncated: false, vms: [] }, refreshing: false, offline: opts.offline ?? false }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) =>
      ok({ jobId: "j", runId: "r1", action: req.params.action, status: "queued", expiresAt: "2026-12-05T11:00:00Z" }),
    "GET /winmod/runs/:id": () =>
      ok({ runId: "r1", deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: true, data: { done: true, old: "{}", new: "{}", restartNeeded: opts.restartNeeded ?? false } }),
  });
  renderWithProviders(<Overview device={HOST} />);
  return api;
}

describe("the Overview's host buttons", () => {
  it("offers Settings and Restart to someone who may manage, and not to a viewer", async () => {
    show(MANAGER);
    expect(await screen.findByRole("button", { name: /Settings/ })).toBeEnabled();
    expect(screen.getByRole("button", { name: /Restart Hyper-V service/ })).toBeEnabled();
  });

  it("hides them from a viewer", async () => {
    show(VIEWER);
    await screen.findByText("Virtual machine folder");
    expect(screen.queryByRole("button", { name: /Settings/ })).toBeNull();
    expect(screen.queryByRole("button", { name: /Restart Hyper-V service/ })).toBeNull();
  });

  it("disables them while the computer is offline, and says so", async () => {
    show(MANAGER, { offline: true });
    const settings = await screen.findByRole("button", { name: /Settings/ });
    expect(settings).toBeDisabled();
    expect(settings).toHaveAttribute("title", "This computer is offline.");
    expect(screen.getByRole("button", { name: /Restart Hyper-V service/ })).toBeDisabled();
  });

  it("opens the restart dialog from its button", async () => {
    show(MANAGER);
    await userEvent.click(await screen.findByRole("button", { name: /Restart Hyper-V service/ }));
    expect(await screen.findByRole("dialog")).toHaveTextContent("Virtual machines keep running");
  });

  it("shows a restart notice after a NUMA change, and its button opens the restart dialog", async () => {
    const api = show(MANAGER, { restartNeeded: true });
    await userEvent.click(await screen.findByRole("button", { name: /Settings/ }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.click(within(dialog).getByRole("checkbox", { name: /NUMA node/ }));
    await userEvent.type(within(dialog).getByRole("textbox", { name: /Type the computer/ }), "HV-HOST");
    await userEvent.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(api.callsTo("POST /devices/:id/winmod/:action")).toHaveLength(1));
    expect(await screen.findByText("The NUMA spanning setting counts after the Hyper-V service restarts.")).toBeInTheDocument();
    const notice = screen.getByText(/NUMA spanning setting counts/).closest("div")!;
    await userEvent.click(within(notice.parentElement!).getByRole("button", { name: "Restart Hyper-V service" }));
    expect(await screen.findByRole("dialog")).toHaveTextContent("Restart the Hyper-V service");
  });
});
