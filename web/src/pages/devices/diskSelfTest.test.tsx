import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DiskHealth } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, diskHealth, history, inventory, jobRun, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// Drive self-tests (ADR-0065, slice 7), in a disk's panel.

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const LINUX = device("d1", "DB-01", { platform: "linux", osDescription: "Debian GNU/Linux 13 (trixie)", agent: AGENT });
const WINDOWS = device("d1", "WIN-01", { platform: "windows", osDescription: "Windows Server 2025", agent: AGENT });
const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "job.view", "disk.selftest"] });
const TECH = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "job.view", "script.run"] });

const KEY = "0123456789abcdef0123456789abcdef";
const DISK: DiskHealth = diskHealth(KEY, "sda", { model: "Example SSD", protocol: "ata", route: "sg" });
const GONE: DiskHealth = diskHealth("fedcba9876543210fedcba9876543210", "sdb", { model: "Old", missingSince: "2026-10-29T08:00:00Z", state: "unknown", reason: "missing" });

const START = "POST /devices/:id/disks/:key/self-test";

function routes(session: ReturnType<typeof sessionView>, dev = LINUX, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(dev),
    "GET /devices/:id/inventory": ok({ inventory: inventory({ disks: [] }), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [DISK, GONE] }),
    "GET /devices/:id/disks/:key": ok({ ...DISK, history: [], alerts: [] }),
    "GET /job-runs": ok({ items: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

async function openDisk(name: string) {
  const user = userEvent.setup();
  renderApp("/devices/d1?tab=hardware");
  await user.click(await screen.findByRole("button", { name }));
  return { user, panel: await screen.findByRole("dialog", { name }) };
}

describe("a disk's self-test", () => {
  it("asks first, then starts the short test and says where to read the result", async () => {
    const server = installFakeApi(routes(ADMIN, LINUX, { [START]: () => ({ status: 202, body: { id: "j1", kind: "disk_selftest" } }) }));
    const { user, panel } = await openDisk("sda");
    await user.click(within(panel).getByRole("button", { name: "Short self-test" }));
    const ask = await screen.findByRole("dialog", { name: "Start a short self-test on sda" });
    expect(server.callsTo(START)).toHaveLength(0);
    expect(within(ask).getByText(/about two minutes/)).toBeInTheDocument();
    await user.click(within(ask).getByRole("button", { name: "Start short test" }));
    await waitFor(() => expect(server.callsTo(START)).toHaveLength(1));
    expect(server.callsTo(START)[0]!.body).toEqual({ action: "short" });
    expect(await screen.findByText(/Read its log afterwards for the result/)).toBeInTheDocument();
  });

  it("warns that an extended test takes hours, and starts it", async () => {
    const server = installFakeApi(routes(ADMIN, LINUX, { [START]: () => ({ status: 202, body: { id: "j2", kind: "disk_selftest" } }) }));
    const { user, panel } = await openDisk("sda");
    await user.click(within(panel).getByRole("button", { name: "Extended self-test" }));
    const ask = await screen.findByRole("dialog", { name: "Start an extended self-test on sda" });
    expect(within(ask).getByText(/take hours/)).toBeInTheDocument();
    await user.click(within(ask).getByRole("button", { name: "Start extended test" }));
    await waitFor(() => expect(server.callsTo(START)[0]!.body).toEqual({ action: "extended" }));
  });

  it("reads the log with no question, and lists the disk's runs with a link to their output", async () => {
    const run = jobRun("r1", "d1", "DB-01", "succeeded", { jobId: "j9", scriptName: "Drive self-test log: sda" });
    const other = jobRun("r2", "d1", "DB-01", "succeeded", { jobId: "j8", scriptName: "Drive short self-test: sdb" });
    const server = installFakeApi(
      routes(ADMIN, LINUX, { [START]: () => ({ status: 202, body: { id: "j3", kind: "disk_selftest" } }), "GET /job-runs": ok({ items: [run, other] }) }),
    );
    const { user, panel } = await openDisk("sda");
    expect(await within(panel).findByRole("link", { name: "Output" })).toHaveAttribute("href", "/jobs/j9/runs/r1");
    expect(within(panel).getAllByRole("link", { name: "Output" })).toHaveLength(1);
    await user.click(within(panel).getByRole("button", { name: "Show self-test log" }));
    await waitFor(() => expect(server.callsTo(START)[0]!.body).toEqual({ action: "log" }));
  });

  it("shows the server's refusal in the question", async () => {
    installFakeApi(routes(ADMIN, LINUX, { [START]: fail(409, "no_agent", "smartctl cannot start that.") }));
    const { user, panel } = await openDisk("sda");
    await user.click(within(panel).getByRole("button", { name: "Short self-test" }));
    const ask = await screen.findByRole("dialog", { name: "Start a short self-test on sda" });
    await user.click(within(ask).getByRole("button", { name: "Start short test" }));
    expect(await within(ask).findByText("smartctl cannot start that.")).toBeInTheDocument();
  });

  it("is not offered without the right to run self-tests", async () => {
    installFakeApi(routes(TECH));
    const { panel } = await openDisk("sda");
    expect(within(panel).queryByRole("heading", { name: "Self-test" })).not.toBeInTheDocument();
  });

  it("is offered on a Windows computer too, without the smartctl words, and starts the test the same way", async () => {
    const server = installFakeApi(routes(ADMIN, WINDOWS, { [START]: () => ({ status: 202, body: { id: "j5", kind: "disk_selftest" } }) }));
    const { user, panel } = await openDisk("sda");
    expect(within(panel).getByRole("heading", { name: "Self-test" })).toBeInTheDocument();
    expect(within(panel).queryByText(/smartctl/)).not.toBeInTheDocument();
    expect(within(panel).getByText(/sends the drive's own self-test command itself/)).toBeInTheDocument();
    expect(within(panel).getByText(/a failed test makes the disk Failing/)).toBeInTheDocument();
    await user.click(within(panel).getByRole("button", { name: "Short self-test" }));
    const ask = await screen.findByRole("dialog", { name: "Start a short self-test on sda" });
    await user.click(within(ask).getByRole("button", { name: "Start short test" }));
    await waitFor(() => expect(server.callsTo(START)[0]!.body).toEqual({ action: "short" }));
  });

  it("says on a Linux computer that smartctl is needed", async () => {
    installFakeApi(routes(ADMIN, LINUX));
    const { panel } = await openDisk("sda");
    expect(within(panel).getByText(/needs smartctl/)).toBeInTheDocument();
  });

  it("is not offered on a computer that is neither Linux nor Windows", async () => {
    installFakeApi(routes(ADMIN, device("d1", "MAC-01", { platform: "macos", osDescription: "macOS", agent: AGENT })));
    const { panel } = await openDisk("sda");
    expect(within(panel).queryByRole("heading", { name: "Self-test" })).not.toBeInTheDocument();
  });

  it("is not offered for a disk the report no longer lists", async () => {
    installFakeApi(routes(ADMIN, LINUX, { "GET /devices/:id/disks/:key": ok({ ...GONE, history: [], alerts: [] }) }));
    const { panel } = await openDisk("sdb");
    expect(within(panel).queryByRole("heading", { name: "Self-test" })).not.toBeInTheDocument();
  });
});
