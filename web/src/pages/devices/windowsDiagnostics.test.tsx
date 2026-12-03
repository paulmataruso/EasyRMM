import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, jobRun, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// Windows' volume scan and memory test (ADR-0065, slice 7), on a Windows computer's Hardware tab.

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const WINDOWS = device("d1", "WIN-01", { platform: "windows", osDescription: "Windows Server 2025", agent: AGENT });
const LINUX = device("d1", "DB-01", { platform: "linux", osDescription: "Debian GNU/Linux 13 (trixie)", agent: AGENT });
const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "job.view", "disk.selftest"] });
const TECH = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "job.view", "script.run"] });

const DIAGNOSE = "POST /devices/:id/windows-diagnostics";
const WIN_INV = inventory({ os: { name: "Windows Server 2025", id: "windows", version: "10.0", kernel: "26100", timezone: "UTC" }, disks: [] });

function routes(session: ReturnType<typeof sessionView>, dev = WINDOWS, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(dev),
    "GET /devices/:id/inventory": ok({
      inventory: dev.platform === "windows" ? WIN_INV : inventory({ disks: [] }),
      metrics: metrics({ filesystems: [{ mount: "D:\\", device: "D:", type: "NTFS", totalBytes: 100, usedBytes: 10 }] }),
    }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "GET /job-runs": ok({ items: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

async function open() {
  const user = userEvent.setup();
  renderApp("/devices/d1?tab=hardware");
  const card = (await screen.findByRole("heading", { name: "Volume scan and memory test" })).closest("section")!;
  return { user, card: within(card as HTMLElement) };
}

const accepted = () => ({ status: 202, body: { id: "j1", kind: "disk_selftest" } });

describe("Windows volume scan and memory test", () => {
  it("scans the first drive the computer shows, after asking, as a read-only scan", async () => {
    const server = installFakeApi(routes(ADMIN, WINDOWS, { [DIAGNOSE]: accepted }));
    const { user, card } = await open();
    expect(card.getByLabelText("Drive")).toHaveValue("D:");
    expect(card.getByText(/online, read-only scan/)).toBeInTheDocument();
    await user.click(card.getByRole("button", { name: "Scan volume" }));
    const ask = await screen.findByRole("dialog", { name: "Scan drive D:" });
    expect(server.callsTo(DIAGNOSE)).toHaveLength(0);
    await user.click(within(ask).getByRole("button", { name: "Start scan" }));
    await waitFor(() => expect(server.callsTo(DIAGNOSE)[0]!.body).toEqual({ action: "chkdsk", volume: "D:" }));
    expect(await screen.findByText(/Started the scan of D:/)).toBeInTheDocument();
  });

  it("refuses a drive that is not a letter and a colon before asking anything", async () => {
    const server = installFakeApi(routes(ADMIN, WINDOWS, { [DIAGNOSE]: accepted }));
    const { user, card } = await open();
    const field = card.getByLabelText("Drive");
    await user.clear(field);
    await user.type(field, "C");
    expect(await card.findByText("A letter and a colon, like C:")).toBeInTheDocument();
    expect(card.getByRole("button", { name: "Scan volume" })).toBeDisabled();
    await user.type(field, ":");
    await waitFor(() => expect(card.getByRole("button", { name: "Scan volume" })).toBeEnabled());
    expect(server.callsTo(DIAGNOSE)).toHaveLength(0);
  });

  it("schedules the memory test only after saying that the next restart runs it and that EasyRMM does not restart", async () => {
    const server = installFakeApi(routes(ADMIN, WINDOWS, { [DIAGNOSE]: accepted }));
    const { user, card } = await open();
    await user.click(card.getByRole("button", { name: "Schedule memory test" }));
    const ask = await screen.findByRole("dialog", { name: "Schedule the memory test" });
    expect(within(ask).getByText(/next time this computer restarts/)).toBeInTheDocument();
    expect(within(ask).getByText(/does not restart it now/)).toBeInTheDocument();
    expect(server.callsTo(DIAGNOSE)).toHaveLength(0);
    await user.click(within(ask).getByRole("button", { name: "Schedule memory test" }));
    await waitFor(() => expect(server.callsTo(DIAGNOSE)[0]!.body).toEqual({ action: "memtest" }));
  });

  it("takes the schedule back and shows the last result with no question (neither changes anything that can hurt)", async () => {
    const server = installFakeApi(routes(ADMIN, WINDOWS, { [DIAGNOSE]: accepted }));
    const { user, card } = await open();
    await user.click(card.getByRole("button", { name: "Cancel the scheduled test" }));
    await waitFor(() => expect(server.callsTo(DIAGNOSE)[0]!.body).toEqual({ action: "memtest_cancel" }));
    await user.click(card.getByRole("button", { name: "Show last result" }));
    await waitFor(() => expect(server.callsTo(DIAGNOSE)[1]!.body).toEqual({ action: "memtest_result" }));
  });

  it("lists this computer's runs with a link to their output, and not the self-tests'", async () => {
    const mine = jobRun("r1", "d1", "WIN-01", "succeeded", { jobId: "j9", scriptName: "Windows diagnostic: volume scan D:" });
    const other = jobRun("r2", "d1", "WIN-01", "succeeded", { jobId: "j8", scriptName: "Drive short self-test: PhysicalDrive0" });
    installFakeApi(routes(ADMIN, WINDOWS, { "GET /job-runs": ok({ items: [mine, other] }) }));
    const { card } = await open();
    expect(await card.findByRole("link", { name: "Output" })).toHaveAttribute("href", "/jobs/j9/runs/r1");
    expect(card.getAllByRole("link", { name: "Output" })).toHaveLength(1);
    expect(card.getByText("volume scan D:")).toBeInTheDocument();
  });

  it("shows the server's refusal in the question", async () => {
    installFakeApi(routes(ADMIN, WINDOWS, { [DIAGNOSE]: fail(409, "no_agent", "The agent is too old.") }));
    const { user, card } = await open();
    await user.click(card.getByRole("button", { name: "Scan volume" }));
    const ask = await screen.findByRole("dialog", { name: "Scan drive D:" });
    await user.click(within(ask).getByRole("button", { name: "Start scan" }));
    expect(await within(ask).findByText("The agent is too old.")).toBeInTheDocument();
  });

  it("is not offered without the right to run self-tests", async () => {
    installFakeApi(routes(TECH));
    renderApp("/devices/d1?tab=hardware");
    expect(await screen.findByRole("heading", { name: "Operating system" })).toBeInTheDocument();
    expect(screen.queryByRole("heading", { name: "Volume scan and memory test" })).not.toBeInTheDocument();
  });

  it("is not offered on a Linux computer", async () => {
    installFakeApi(routes(ADMIN, LINUX));
    renderApp("/devices/d1?tab=hardware");
    expect(await screen.findByRole("heading", { name: "Operating system" })).toBeInTheDocument();
    expect(screen.queryByRole("heading", { name: "Volume scan and memory test" })).not.toBeInTheDocument();
  });
});
