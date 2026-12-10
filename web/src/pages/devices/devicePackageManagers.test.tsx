import { describe, expect, it } from "vitest";
import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import type { PackageManagersState } from "../../api/types";
import { fail, installFakeApi, ok } from "../../test/fakeApi";
import { device, inventory } from "../../test/fixtures";
import { managerSummary, PackageManagersCard } from "./DevicePackageManagers";

// The package managers card of a Windows computer (ADR-0112): green only for a manager that was run and worked, the
// reason for one that did not, and the Repair button.

const GOOD: PackageManagersState = {
  winget: { present: true, ok: true, version: "1.30.320" },
  choco: { present: true, ok: true, version: "2.7.5" },
  checkedAt: new Date(Date.now() - 2 * 3600_000).toISOString(),
};

function show(pm: PackageManagersState | null | undefined, extra: Parameters<typeof device>[2] = {}) {
  const d = device("d1", "WIN-01", { canManageSoftware: true, online: true, ...extra });
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <PackageManagersCard device={d} inventory={inventory({ packageManager: "windows", packageManagers: pm })} />
    </QueryClientProvider>,
  );
}

describe("PackageManagersCard", () => {
  it("shows both working, with versions and when they were checked", () => {
    show(GOOD);
    expect(screen.getAllByText("Working")).toHaveLength(2);
    expect(screen.getByText("Version 1.30.320")).toBeInTheDocument();
    expect(screen.getByText("Version 2.7.5")).toBeInTheDocument();
    expect(screen.getByText(/^Checked/)).toHaveTextContent("Checked 2 hours ago.");
  });

  it("is amber with the reason for one that is not installed or does not work", () => {
    show({
      winget: { present: false, ok: false, reason: "Could not download winget: no internet access from this computer." },
      choco: { present: true, ok: false, version: "2.7.5", reason: "Chocolatey needs .NET Framework 4.8: restart the computer, and it is tried again." },
    });
    expect(screen.getByText("Not installed")).toBeInTheDocument();
    expect(screen.getByText("Needs attention")).toBeInTheDocument();
    expect(screen.getByText(/no internet access from this computer/)).toBeInTheDocument();
    expect(screen.getByText(/needs .NET Framework 4.8/)).toBeInTheDocument();
    expect(screen.queryByText("Working")).not.toBeInTheDocument();
  });

  it("says so for an agent that does not report them", () => {
    show(null);
    expect(screen.getByText(/does not report its package managers/)).toBeInTheDocument();
  });

  it("repairs on the button, once, and shows the result when the computer reports", async () => {
    const api = installFakeApi({ "POST /devices/:id/package-managers/repair": { status: 202, body: { started: true } } });
    const user = userEvent.setup();
    show({ ...GOOD, winget: { present: false, ok: false, reason: "Not installed." } });
    await user.click(screen.getByRole("button", { name: "Repair" }));
    expect(await screen.findByRole("status")).toHaveTextContent("Repair started");
    expect(api.callsTo("POST /devices/:id/package-managers/repair")).toHaveLength(1);
    expect(api.call("POST /devices/:id/package-managers/repair").path).toBe("/devices/d1/package-managers/repair");
    expect(screen.getByRole("button", { name: "Repair" })).toBeDisabled();
  });

  it("shows the server's sentence when the repair is refused", async () => {
    installFakeApi({ "POST /devices/:id/package-managers/repair": fail(422, "invalid", "This step runs on Windows; X is not a Windows device.") });
    const user = userEvent.setup();
    show(GOOD);
    await user.click(screen.getByRole("button", { name: "Repair" }));
    expect(await screen.findByRole("alert")).toHaveTextContent("This step runs on Windows");
  });

  it("offers no Repair to someone who may not manage software, or for a computer that is offline", () => {
    show(GOOD, { canManageSoftware: false });
    expect(screen.queryByRole("button", { name: "Repair" })).not.toBeInTheDocument();
  });

  it("disables Repair on an offline computer", () => {
    show(GOOD, { online: false, remoteOnline: false });
    expect(screen.getByRole("button", { name: "Repair" })).toBeDisabled();
  });

  it("summarises one manager", () => {
    expect(managerSummary({ present: true, ok: true, version: "1.0" })).toEqual({ tone: "ok", label: "Working", detail: "Version 1.0" });
    expect(managerSummary({ present: true, ok: false })).toEqual({ tone: "warn", label: "Needs attention", detail: "" });
  });
});
