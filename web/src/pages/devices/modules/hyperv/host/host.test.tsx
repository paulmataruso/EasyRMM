import { describe, expect, it, vi } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { HYPERV_REFUSALS } from "../refusals";
import { HostSettingsDialog, type HostSet } from "./HostSettingsDialog";
import { RestartServiceDialog } from "./RestartServiceDialog";

// WP-H's dialogs (ADR-0099 section 4): host settings and the service restart, both confirmed with the computer's name.

const HOST = { logicalProcessors: 4, memoryBytes: 1, memoryFreeBytes: 1, vmPath: "C:\\VMs", vhdPath: "C:\\Disks", numaSpanning: true, enhancedSession: false, defaultVersion: "12.0",
  migration: { enabled: false, authentication: "cred_ssp", performance: "compression", maxMigrations: 2, maxStorageMigrations: 2, networks: [] } };
const dev = device("d1", "HV-HOST");

/** The fake API answers a change with a run that finishes as the test says: data, or a refusal code. */
function setup(answer: { data?: unknown; code?: string }) {
  return installFakeApi({
    ...baseRoutes(sessionView()),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) =>
      ok({ jobId: "j", runId: "r1", action: req.params.action, status: "queued", expiresAt: "2026-12-05T11:00:00Z" }),
    "GET /winmod/runs/:id": () =>
      ok(
        answer.code
          ? { runId: "r1", deviceId: "d1", action: "x", version: 1, status: "failed", finishedAt: "2026-12-05T10:00:00Z", ok: false, failure: { code: answer.code, message: "script text" } }
          : { runId: "r1", deviceId: "d1", action: "x", version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: true, data: answer.data },
      ),
  });
}

function showSettings() {
  const onDone = vi.fn<(r: HostSet) => void>();
  const onClose = vi.fn();
  renderWithProviders(<HostSettingsDialog device={dev} host={HOST} onClose={onClose} onDone={onDone} />);
  return { onDone, onClose };
}
const save = () => screen.getByRole("button", { name: "Save" });
const typeName = () => userEvent.type(screen.getByRole("textbox", { name: /Type the computer/ }), "HV-HOST");

describe("host settings", () => {
  it("shows the three groups with the host's values, and offers Save only when something changed and the name is typed", async () => {
    setup({ data: {} });
    showSettings();
    expect(screen.getByText("Where new files go")).toBeInTheDocument();
    expect(screen.getByText("Memory")).toBeInTheDocument();
    expect(screen.getByText("Connecting")).toBeInTheDocument();
    expect(screen.getByLabelText("Virtual machines")).toHaveValue("C:\\VMs");
    expect(screen.getByLabelText("Virtual hard disks")).toHaveValue("C:\\Disks");
    expect(screen.getByRole("checkbox", { name: /NUMA node/ })).toBeChecked();
    expect(screen.getByRole("checkbox", { name: /enhanced session/i })).not.toBeChecked();
    await typeName();
    expect(save()).toBeDisabled(); // nothing changed
    await userEvent.click(screen.getByRole("checkbox", { name: /enhanced session/i }));
    expect(save()).toBeEnabled();
  });

  it("sends only what changed, with the typed confirmation, and reports a restart after a NUMA change", async () => {
    const api = setup({ data: { done: true, old: "{}", new: "{}", restartNeeded: true } });
    const { onDone } = showSettings();
    await userEvent.click(screen.getByRole("checkbox", { name: /NUMA node/ }));
    const vm = screen.getByLabelText("Virtual machines");
    await userEvent.clear(vm);
    await userEvent.type(vm, "D:\\NewVMs");
    expect(save()).toBeDisabled(); // the name is not typed yet
    await typeName();
    await userEvent.click(save());
    await waitFor(() => expect(onDone).toHaveBeenCalledTimes(1));
    expect(onDone.mock.calls[0]![0].restartNeeded).toBe(true);
    const call = api.call("POST /devices/:id/winmod/:action");
    expect(call.params.action).toBe("hyperv.host_set");
    expect(call.body).toEqual({ params: { device: "HV-HOST", vmPath: "D:\\NewVMs", numaSpanning: false }, confirm: "hyperv.host_set:HV-HOST" });
  });

  it("does not allow an empty folder", async () => {
    setup({ data: {} });
    showSettings();
    await userEvent.clear(screen.getByLabelText("Virtual hard disks"));
    await userEvent.click(screen.getByRole("checkbox", { name: /enhanced session/i }));
    await typeName();
    expect(save()).toBeDisabled();
  });

  it("says a refused folder in the table's words", async () => {
    setup({ code: "path_refused" });
    const { onDone } = showSettings();
    await userEvent.click(screen.getByRole("checkbox", { name: /enhanced session/i }));
    await typeName();
    await userEvent.click(save());
    expect(await screen.findByText(HYPERV_REFUSALS.path_refused!)).toBeInTheDocument();
    expect(onDone).not.toHaveBeenCalled();
  });
});

describe("restart the Hyper-V service", () => {
  it("says what it does, needs the computer's name, and sends the confirmed request", async () => {
    const api = setup({ data: { done: true } });
    const onClose = vi.fn();
    renderWithProviders(<RestartServiceDialog device={dev} onClose={onClose} />);
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/Virtual machines keep running/)).toBeInTheDocument();
    expect(within(dialog).getByText(/stops being tracked/)).toBeInTheDocument();
    const go = within(dialog).getByRole("button", { name: "Restart service" });
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox"), "HV-HOST");
    await userEvent.click(go);
    await waitFor(() => expect(onClose).toHaveBeenCalled());
    const call = api.call("POST /devices/:id/winmod/:action");
    expect(call.params.action).toBe("hyperv.service_restart");
    expect(call.body).toEqual({ params: { device: "HV-HOST" }, confirm: "hyperv.service_restart:HV-HOST" });
  });

  it("tells a person to wait when a job is running", async () => {
    setup({ code: "jobs_running" });
    const onClose = vi.fn();
    renderWithProviders(<RestartServiceDialog device={dev} onClose={onClose} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "HV-HOST");
    await userEvent.click(within(dialog).getByRole("button", { name: "Restart service" }));
    expect(await within(dialog).findByText(HYPERV_REFUSALS.jobs_running!)).toBeInTheDocument();
    expect(onClose).not.toHaveBeenCalled();
  });

  it("has a sentence for each refusal the host scripts print", () => {
    for (const code of ["jobs_running", "clustered_host"]) expect(HYPERV_REFUSALS[code]).toBeTruthy();
  });
});
