import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Device, DeviceScriptRun } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView, type FakeRequest } from "../../test/fakeApi";
import { device, job, jobRun, org, script, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const ADMIN = sessionView({
  permissions: ["org.view", "site.view", "device.view", "script.view", "script.manage", "script.run", "job.view", "job.manage", "job.view_sensitive"],
});

const MARKER = "line-from-the-script-7f3a";

function run(id: string, status: Parameters<typeof jobRun>[3], extra: Partial<DeviceScriptRun> = {}): DeviceScriptRun {
  return { ...jobRun(id, "d1", "Front desk PC", status, { canViewOutput: true, stdoutBytes: 40, stderrBytes: 0, outputRemovedAt: null }), startedBy: "ana@example.com", ...extra };
}

const lists = {
  "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
  "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
  "GET /devices": ok({ items: [device("d1", "Front desk PC")] }),
  "GET /devices/:id": ok(device("d1", "Front desk PC")),
  "GET /scripts": ok({ items: [] }),
};

const PATH = "/scripts?library=o1&deviceId=d1";

describe("a device's script runs on the Scripts page", () => {
  it("is offered by choosing a device, and lists the runs with what each one needs", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...baseRoutes(ADMIN), ...lists, "GET /devices/:id/script-runs": ok({ items: [run("r1", "succeeded"), run("r2", "failed", { exitCode: 2 })] }) });
    renderApp("/scripts?library=o1");
    const choose = await screen.findByLabelText("Device");
    await screen.findByRole("option", { name: "Front desk PC" });
    await user.selectOptions(choose, "Front desk PC");
    const heading = await screen.findByRole("heading", { name: "Runs on this device" });
    const section = heading.closest("section")!;
    const rows = await within(section).findAllByRole("row");
    expect(rows).toHaveLength(3);
    expect(within(rows[1]!).getByText("ana@example.com")).toBeInTheDocument();
    expect(within(rows[1]!).getByText("Succeeded")).toBeInTheDocument();
    expect(within(rows[2]!).getByText("2")).toBeInTheDocument();
  });

  it("reads a run's output only when it is opened, then shows it with copy and download", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      ...lists,
      "GET /devices/:id/script-runs": ok({ items: [run("r1", "succeeded")] }),
      "GET /job-runs/:id/output": ok({ stdout: `${MARKER}\n[… 5242880 bytes omitted …]\nend\n`, stderr: "", stdoutTruncated: true, stderrTruncated: false }),
    });
    renderApp(PATH);
    const toggle = await screen.findByRole("button", { name: /Show the output of Disk usage/ });
    expect(server.callsTo("GET /job-runs/:id/output")).toHaveLength(0);
    expect(screen.queryByText(new RegExp(MARKER))).not.toBeInTheDocument();

    await user.click(toggle);
    expect(await screen.findByText(new RegExp(MARKER))).toBeInTheDocument();
    expect(server.callsTo("GET /job-runs/:id/output")).toHaveLength(1);
    expect(screen.getByRole("button", { name: "Download standard output" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /Copy/ })).toBeInTheDocument();
    expect(screen.getByText(/too long to keep whole/)).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: /Hide the output of Disk usage/ }));
    expect(screen.queryByText(new RegExp(MARKER))).not.toBeInTheDocument();
  });

  it("shows a running script's live output, and says so for those who may not read output", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      ...lists,
      "GET /devices/:id/script-runs": ok({
        items: [run("r1", "running", { stdoutBytes: undefined, stderrBytes: undefined }), run("r2", "succeeded", { canViewOutput: false, stdoutBytes: undefined, stderrBytes: undefined })],
      }),
      "GET /job-runs/:id/live-output": ok({ position: 12, tail: "working on it\n", running: true }),
    });
    renderApp(PATH);
    const buttons = await screen.findAllByRole("button", { name: /Show the output of Disk usage/ });
    await user.click(buttons[0]!);
    expect(await screen.findByText(/working on it/)).toBeInTheDocument();
    expect(server.callsTo("GET /job-runs/:id/output")).toHaveLength(0);

    await user.click(buttons[1]!);
    expect(await screen.findByText(/Hidden: you need permission/)).toBeInTheDocument();
    expect(server.callsTo("GET /job-runs/:id/output")).toHaveLength(0);
  });

  it("explains removed output, no output, an empty device and a failed load", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...baseRoutes(ADMIN),
      ...lists,
      "GET /devices/:id/script-runs": ok({
        items: [run("r1", "succeeded", { stdoutBytes: 0, stderrBytes: 0 }), run("r2", "succeeded", { outputRemovedAt: "2026-11-02T10:00:00Z" })],
      }),
    });
    renderApp(PATH);
    const toggles = await screen.findAllByRole("button", { name: /Show the output of/ });
    await user.click(toggles[0]!);
    expect(await screen.findByText(/printed nothing/)).toBeInTheDocument();
    await user.click(toggles[1]!);
    expect(await screen.findByText(/The output was removed/)).toBeInTheDocument();
  });

  it("says plainly when no script has run, and when the list cannot load", async () => {
    installFakeApi({ ...baseRoutes(ADMIN), ...lists, "GET /devices/:id/script-runs": ok({ items: [] }) });
    const first = renderApp(PATH);
    expect(await screen.findByText("No script has run on this device")).toBeInTheDocument();
    first.unmount();

    installFakeApi({ ...baseRoutes(ADMIN), ...lists, "GET /devices/:id/script-runs": fail(500, "server_error", "Boom") });
    renderApp(PATH);
    expect(await screen.findByText("Could not load this data")).toBeInTheDocument();
  });

  it("pages: older runs load only when asked for", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(ADMIN),
      ...lists,
      "GET /devices/:id/script-runs": (r: FakeRequest) =>
        r.query.get("cursor") === "page2" ? ok({ items: [run("r3", "succeeded", { scriptName: "Older script" })] }) : ok({ items: [run("r1", "succeeded")], next: "page2" }),
    });
    renderApp(PATH);
    await user.click(await screen.findByRole("button", { name: "Show older runs" }));
    expect(await screen.findByRole("button", { name: /Show the output of Older script/ })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /Show the output of Disk usage/ })).toBeInTheDocument();
    await waitFor(() => expect(server.callsTo("GET /devices/:id/script-runs")).toHaveLength(2));
    expect(screen.queryByRole("button", { name: "Show older runs" })).not.toBeInTheDocument();
  });
});

describe("running a script from a device's view of the Scripts page", () => {
  const scripts = [
    script("sc1", "Disk usage", { shell: "powershell", category: "Storage" }),
    script("sc2", "Restart print spooler", { shell: "powershell", category: "Services", description: "Stops and starts the spooler.", favorite: true }),
    script("sc3", "Read only", { shell: "powershell", canRun: false }),
  ];
  const agented = device("d1", "Front desk PC", {
    canRunScripts: true,
    agent: { version: "1.0.0", connected: true, lastSeenAt: "2026-12-26T10:00:00Z", accepts: [] } as unknown as Device["agent"],
  });
  const routes = {
    ...baseRoutes(ADMIN),
    ...lists,
    "GET /devices/:id": ok(agented),
    "GET /scripts": ok({ items: scripts }),
    "GET /scripts/:id": ok(script("sc2", "Restart print spooler", { shell: "powershell", body: "Restart-Service spooler" })),
    "GET /patching": ok({ configured: false }),
    "GET /script-categories": ok({ items: ["Storage", "Services"] }),
  };

  it("lists the scripts favourites first, narrows them by typing, and says why one cannot run", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes, "GET /devices/:id/script-runs": ok({ items: [] }) });
    renderApp(PATH);
    const card = await screen.findByRole("region", { name: "Run a script" });
    await within(card).findByRole("button", { name: "Run Disk usage" });
    await waitFor(() => expect(within(card).getByRole("button", { name: "Run Disk usage" })).toBeEnabled());
    expect(within(card).getAllByRole("button", { name: /^Run / }).map((b) => b.getAttribute("aria-label"))).toEqual(["Run Restart print spooler", "Run Disk usage", "Run Read only"]);
    expect(within(card).getByRole("button", { name: "Run Read only" })).toBeDisabled();
    expect(within(card).getByText("Your role does not run this script here.")).toBeInTheDocument();

    await user.type(within(card).getByLabelText("Search scripts"), "spooler");
    expect(within(card).queryByRole("button", { name: "Run Disk usage" })).not.toBeInTheDocument();
    expect(screen.getByTestId("location")).toHaveTextContent("q=spooler");
  });

  it("runs on the chosen device through the Run dialog, and the new run opens in the history", async () => {
    const user = userEvent.setup();
    let started = false;
    const server = installFakeApi({
      ...routes,
      "GET /devices/:id/script-runs": () => ok({ items: started ? [run("r9", "running", { jobId: "j9", stdoutBytes: undefined, stderrBytes: undefined })] : [] }),
      "GET /job-runs/:id/live-output": ok({ position: 12, tail: "spooler restarting\n", running: true }),
      "POST /jobs": () => {
        started = true;
        return { status: 201, body: job("j9", "Restart print spooler", { total: 1 }) };
      },
    });
    renderApp(PATH);
    await user.click(await screen.findByRole("button", { name: "Run Restart print spooler" }));
    const dialog = await screen.findByRole("dialog", { name: "Run Restart print spooler" });
    await user.click(within(dialog).getByRole("button", { name: "Run" }));
    expect(server.call("POST /jobs").body).toMatchObject({ scriptId: "sc2", deviceIds: ["d1"] });
    expect(await screen.findByText(/spooler restarting/)).toBeInTheDocument();
    expect(screen.getByRole("link", { name: /Open the run/ })).toHaveAttribute("href", "/jobs/j9/runs/r9");
    // The person stays on the device's scripts.
    expect(screen.getByTestId("location")).toHaveTextContent("deviceId=d1");
  });
});
