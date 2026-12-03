import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { PackageGap, RepairPlan } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// The both-agents check (ADR-0096): the device page, the Devices list, the Repair step and the console-wide warning.

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const MANAGER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "device.edit", "patch.manage"] });

const plan = (extra: Partial<RepairPlan> = {}): RepairPlan => ({
  down: [],
  repairs: [],
  later: null,
  running: null,
  installPatching: true,
  summary: "The EasyPatch agent is missing: the EasyRMM agent will install it at its next check-in.",
  ...extra,
});

const MISSING = { state: "missing", reason: "The EasyPatch agent is not installed yet." } as const;

describe("a device without its patching agent", () => {
  it("says what is missing and lets Repair install it, showing the result", async () => {
    const user = userEvent.setup();
    const d = device("d1", "SRV-01", { platform: "linux", online: true, agent: AGENT, canInstallPatching: true, patchingAgent: MISSING });
    const server = installFakeApi({
      ...baseRoutes(MANAGER),
      ...unreportedRoutes(),
      "GET /devices/:id": ok(d),
      "GET /devices/:id/repairs": ok({ items: [] }),
      "GET /devices/:id/repair-plan": ok(plan()),
      "POST /devices/:id/repairs": ok({
        id: "p1",
        plan: plan(),
        repairs: [],
        patching: { action: "install", ok: true, message: "The EasyRMM agent installs the EasyPatch agent at its next check-in." },
      }),
    });
    renderApp("/devices/d1");
    expect(await screen.findByText("This device has no linked EasyPatch agent")).toBeInTheDocument();
    expect(screen.getByTestId("patching-agent-reason")).toHaveTextContent("The EasyPatch agent is not installed yet.");
    expect(screen.getByText("Install the EasyPatch agent")).toBeInTheDocument();
    await user.click(await screen.findByRole("button", { name: "Repair" }));
    const dialog = await screen.findByRole("dialog");
    expect(await within(dialog).findByTestId("repair-plan")).toHaveTextContent("The EasyPatch agent is missing");
    await user.click(within(dialog).getByRole("button", { name: "Repair" }));
    expect(await screen.findByText(/Repair started on SRV-01: the EasyPatch agent's install/)).toBeInTheDocument();
    expect(server.callsTo("POST /devices/:id/repairs")).toHaveLength(1);
  });

  it("shows nothing for a device that has both agents", async () => {
    const d = device("d1", "SRV-01", { platform: "linux", online: true, agent: AGENT });
    installFakeApi({ ...baseRoutes(MANAGER), ...unreportedRoutes(), "GET /devices/:id": ok(d), "GET /devices/:id/repairs": ok({ items: [] }) });
    renderApp("/devices/d1");
    await screen.findByText("SRV-01");
    expect(screen.queryByText("This device has no linked EasyPatch agent")).not.toBeInTheDocument();
  });

  it("says a failed install failed, with its reason", async () => {
    const d = device("d1", "SRV-01", { platform: "windows", online: true, agent: AGENT, patchingAgent: { state: "install_failed", reason: "The patching engine has no agent package for Windows arm64." } });
    installFakeApi({ ...baseRoutes(MANAGER), ...unreportedRoutes(), "GET /devices/:id": ok(d), "GET /devices/:id/repairs": ok({ items: [] }) });
    renderApp("/devices/d1");
    expect(await screen.findByTestId("patching-agent-reason")).toHaveTextContent("no agent package for Windows arm64");
    expect(screen.getByText(/Failed/)).toBeInTheDocument();
  });
});

describe("the Devices list", () => {
  it("filters by the check and shows the column", async () => {
    const user = userEvent.setup();
    const ok1 = device("d1", "SRV-01", { platform: "linux", agent: AGENT });
    const bad = device("d2", "SRV-02", { platform: "linux", agent: AGENT, patchingAgent: MISSING });
    const server = installFakeApi({
      ...baseRoutes(MANAGER),
      ...unreportedRoutes(),
      "GET /devices": ({ query }: { query: URLSearchParams }) => ok({ items: query.get("patchingAgent") === "missing" ? [bad] : [ok1, bad] }),
    });
    renderApp("/devices");
    expect(await screen.findByText("SRV-02")).toBeInTheDocument();
    expect(screen.getByText("Patching agent")).toBeInTheDocument();
    expect(screen.getByText("No patching agent")).toBeInTheDocument();
    await user.selectOptions(screen.getByLabelText("Both agents"), "missing");
    expect(await screen.findByText("SRV-02")).toBeInTheDocument();
    expect(screen.queryByText("SRV-01")).not.toBeInTheDocument();
    expect(server.callsTo("GET /devices").some((c) => c.query?.get("patchingAgent") === "missing")).toBe(true);
  });
});

describe("the package warning", () => {
  const gap: PackageGap = {
    platform: "windows",
    arch: "arm64",
    devices: 2,
    without: 2,
    message: "The patching engine has no EasyPatch agent package for Windows arm64 (2 devices, 2 without a linked EasyPatch agent), so it cannot be installed there.",
  };

  it("tells people who manage patching why the install cannot happen", async () => {
    installFakeApi({ ...baseRoutes(MANAGER), ...unreportedRoutes(), "GET /devices": ok({ items: [] }), "GET /patching/package-gaps": ok({ items: [gap] }) });
    renderApp("/devices");
    const banner = await screen.findByTestId("package-gap-banner");
    expect(banner).toHaveTextContent("no EasyPatch agent package for Windows arm64");
  });

  it("is not shown when every platform has a package", async () => {
    installFakeApi({ ...baseRoutes(MANAGER), ...unreportedRoutes(), "GET /devices": ok({ items: [] }), "GET /patching/package-gaps": ok({ items: [] }) });
    renderApp("/devices");
    await screen.findByText("Computers in the organizations you support. Status refreshes every 30 seconds.");
    expect(screen.queryByTestId("package-gap-banner")).not.toBeInTheDocument();
  });
});
