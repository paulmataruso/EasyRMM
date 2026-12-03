import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceHardening } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device, job, jobRun } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// Apply and undo for a Linux device, the way the Windows tab does them: tick modules, then Apply or Undo with the
// person's agreement (ADR-0051).

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const SERVER = device("d1", "DB-01", { platform: "linux", osDescription: "Debian 12", agent: AGENT, canRunScripts: true, canCheckHardening: true });
const HARDENER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "script.run", "job.view", "device.harden"] });
const TECHNICIAN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "script.run", "job.view"] });
const LATEST = "2026-11-01T10:00:00Z";

const TESTED: DeviceHardening = {
  platform: { id: "debian", versionId: "12", family: "debian", container: "none", support: "full" },
  jobId: "j2",
  checkedAt: LATEST,
  modules: [
    { module: "ssh", state: "partly", reason: "Some are in place.", jobId: "j2", checkedAt: LATEST },
    { module: "firewall", state: "not_in_place", reason: "None is in place.", jobId: "j2", checkedAt: LATEST },
    { module: "kernel", state: "in_place", reason: "All in place.", jobId: "j2", checkedAt: LATEST },
    { module: "sudo", state: "not_supported", reason: "sudo-rs.", jobId: "j2", checkedAt: LATEST },
    { module: "luks", state: "not_in_place", reason: "The root filesystem is not on LUKS.", jobId: "j2", checkedAt: LATEST },
  ],
};
const CHECK_ONLY: DeviceHardening = { ...TESTED, platform: { ...TESTED.platform!, support: "check_only" } };

function routes(session: ReturnType<typeof sessionView>, h: DeviceHardening) {
  return {
    ...baseRoutes(session),
    ...unreportedRoutes(),
    "GET /devices/:id": ok(SERVER),
    "GET /devices/:id/hardening": ok(h),
    "GET /job-runs": ok({ items: [jobRun("r2", "d1", "DB-01", "succeeded", { jobId: "j2", scriptName: "Check hardening" })] }),
    "POST /jobs/hardening": () => ({ status: 201, body: job("j9", "Apply hardening", { kind: "hardening" }) }),
  } as Parameters<typeof installFakeApi>[0];
}

describe("a Linux device's hardening, applied and undone from the console", () => {
  it("applies the ticked modules with their options once the person agrees", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(HARDENER, TESTED));
    renderApp("/devices/d1?tab=hardening");
    await screen.findByText("Tick modules to apply or undo them.");
    // A report-only module and one not tested here have no box, and no button shows before one is ticked.
    expect(screen.queryByRole("checkbox", { name: "Choose Disk encryption (LUKS)" })).not.toBeInTheDocument();
    expect(screen.queryByRole("checkbox", { name: "Choose sudo" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Apply…" })).not.toBeInTheDocument();

    await user.click(screen.getByRole("checkbox", { name: "Choose SSH" }));
    await user.click(screen.getByRole("checkbox", { name: "Choose Firewall" }));
    expect(screen.getByText("2 modules chosen.")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Apply…" }));

    const dialog = await screen.findByRole("dialog", { name: "Apply hardening" });
    const apply = within(dialog).getByRole("button", { name: "Apply" });
    expect(apply).toBeDisabled();
    await user.type(within(dialog).getByLabelText("Extra TCP ports to leave open"), "8080, 9000-9100");
    await user.click(within(dialog).getByRole("checkbox", { name: /root's password sign-in/ }));
    await user.click(within(dialog).getByRole("checkbox", { name: /I have read what this change does/ }));
    await user.click(apply);

    await waitFor(() => expect(server.callsTo("POST /jobs/hardening")).toHaveLength(1));
    expect(server.call("POST /jobs/hardening").body).toEqual({
      deviceIds: ["d1"],
      mode: "apply",
      modules: ["ssh", "firewall"],
      options: { allowTcp: ["8080", "9000-9100"], rootPasswordOff: true },
      waitHours: 1,
    });
    expect(await screen.findByText(/Applying hardening on DB-01/)).toBeInTheDocument();
  });

  it("undoes the ticked modules, with no options", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(HARDENER, TESTED));
    renderApp("/devices/d1?tab=hardening");
    await user.click(await screen.findByRole("checkbox", { name: "Choose Kernel parameters" }));
    await user.click(screen.getByRole("button", { name: "Undo…" }));
    const dialog = await screen.findByRole("dialog", { name: "Undo hardening" });
    expect(within(dialog).queryByText("Options")).not.toBeInTheDocument();
    await user.click(within(dialog).getByRole("checkbox", { name: /I have read what this change does/ }));
    await user.click(within(dialog).getByRole("button", { name: "Undo" }));
    await waitFor(() => expect(server.call("POST /jobs/hardening").body).toEqual({ deviceIds: ["d1"], mode: "undo", modules: ["kernel"], options: {}, waitHours: 1 }));
  });

  it("offers nothing to change where the release is check only", async () => {
    installFakeApi(routes(HARDENER, CHECK_ONLY));
    renderApp("/devices/d1?tab=hardening");
    await screen.findByText("1 of 4 in place");
    expect(screen.queryByRole("checkbox", { name: "Choose SSH" })).not.toBeInTheDocument();
  });

  it("offers nothing to change to someone who may not harden", async () => {
    installFakeApi(routes(TECHNICIAN, TESTED));
    renderApp("/devices/d1?tab=hardening");
    await screen.findByText("1 of 4 in place");
    expect(screen.queryByRole("checkbox", { name: "Choose SSH" })).not.toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Run check…" })).toBeInTheDocument();
  });
});
