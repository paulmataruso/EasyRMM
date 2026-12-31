import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { Permission } from "../../../../../api/types";
import { HYPERV_REFUSALS } from "../refusals";
import type { VmDetail } from "../types";
import { SETTINGS_CARDS } from "./cards";
import { OpenSettings } from "./OpenSettings";
import { memoryProblem } from "./MemoryCard";
import { SETTINGS_AREA } from "./index";
import { nameProblem, RenameVmDialog } from "./RenameVmDialog";
import { SettingsView } from "./SettingsView";

const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const TIME_SYNC = "2497f4de-e9fa-4204-80e4-4b75c46419c0";
const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });

const vmOf = (extra: Partial<VmDetail> = {}): VmDetail => ({
  id: G1, name: "hv-guest-1", state: "off", generation: 2, version: "10.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false, biosSerial: "1234", macs: [],
  notes: "", path: "C:\\HyperV\\hv-guest-1", checkpointPath: "", smartPagingPath: "", autoStartAction: "start_if_running", autoStartDelay: 0, autoStopAction: "save", checkpointType: "production",
  processor: { count: 2, reserve: 0, maximum: 100, weight: 100, compatibility: false, exposeVirtualization: false },
  memory: { dynamic: false, startup: 1 << 30, minimum: 1 << 30, maximum: 1 << 40, buffer: 20, priority: 50 },
  firmware: { secureBoot: true, template: "MicrosoftWindows", bootOrder: ["network", "drive"] },
  security: { tpm: false, shielded: false },
  disks: [], dvds: [], adapters: [],
  integrationServices: [
    { id: TIME_SYNC, name: "Time Synchronization", enabled: true, status: "ok" },
    { id: "6c09bb55-d683-4da0-8931-c9bf705f6480", name: "Guest Service Interface", enabled: false, status: "ok" },
  ],
  metering: false, replication: { state: "disabled", mode: "none", health: "not_applicable" }, checkpointCount: 0, parentCheckpointId: "", shielded: false, job: null,
  ...extra,
});

const MANAGER: Permission[] = ["hyperv.view", "hyperv.manage"];

// The reads of the cards other packages add (the TPM access card of W3-6a): a VM whose TPM is off.
const OTHER_READS: Record<string, unknown> = {
  "hyperv.vm_tpm_status": { vmId: G1, vmName: "hv-guest-1", generation: 2, state: "off", tpm: false, encryptState: false, shielded: false, needsProtector: false, clientAvailable: true,
    protector: { readable: false, length: 0, sha256: "", owner: null, guardians: [] }, hostCanOpen: null, ownerHere: null },
  "hyperv.host_guardians": { available: true, guardians: [], hgs: null, truncated: false },
};

function install(vm: VmDetail, opts: { offline?: boolean; refuse?: { code: string; message: string } } = {}) {
  const runs: FakeRequest[] = [];
  const api = installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", ...MANAGER] })),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
      ok({ action: req.params.action, takenAt: "2026-12-12T10:00:00Z", stale: false, data: OTHER_READS[req.params.action!] ?? vm, refreshing: false, offline: opts.offline ?? false }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs.push(req);
      return ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-12-12T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) => {
      const base = { runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-12-12T10:00:00Z" };
      return ok(opts.refuse ? { ...base, ok: false, failure: opts.refuse } : { ...base, ok: true, data: { done: true, jobId: "", row: null, old: "{}", new: "{}" } });
    },
  });
  return { api, runs };
}

/** Renders the view and waits for the session and the VM's read to arrive: until then every card says the person may only view. */
async function show(vm: VmDetail, opts: Parameters<typeof install>[1] = {}, session?: Permission[]) {
  const made = install(vm, opts);
  if (session) made.api.on("GET /auth/session", ok(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", ...session] })));
  renderWithProviders(<SettingsView device={HOST} vm={vm} />);
  await waitFor(() => expect(made.api.callsTo("POST /devices/:id/winmod-read/:action").length).toBeGreaterThan(0));
  await waitFor(() => expect(made.api.callsTo("GET /auth/session").length).toBeGreaterThan(0));
  await screen.findByRole("heading", { name: "General" });
  await new Promise((r) => setTimeout(r, 50));
  return made;
}

const card = (title: string) => screen.getByRole("heading", { name: title }).closest("section")!;
const confirmWith = async (button: string, typed: string) => {
  const dialog = await screen.findByRole("dialog");
  await userEvent.type(within(dialog).getByRole("textbox"), typed);
  await userEvent.click(within(dialog).getByRole("button", { name: button }));
};

describe("the Settings entry in the registries", () => {
  it("is a view for hyperv.view and a menu entry that is not offered for a clustered or half-made VM", () => {
    expect(SETTINGS_AREA.views.map((v) => [v.id, v.permission])).toEqual([["settings", "hyperv.view"]]);
    const entry = SETTINGS_AREA.vmActions[0]!;
    expect([entry.key, entry.label, entry.permission, entry.tier]).toEqual(["settings", "Settings", "hyperv.view", 1]);
    expect(entry.when!(vmOf())).toBe(true);
    expect(entry.when!(vmOf({ clustered: true }))).toBe(false);
    expect(entry.when!(vmOf({ incomplete: true }))).toBe(false);
  });

  it("offers Rename for hyperv.manage, not for a clustered or half-made VM", () => {
    const entry = SETTINGS_AREA.vmActions[1]!;
    expect([entry.key, entry.label, entry.permission, entry.tier]).toEqual(["rename", "Rename…", "hyperv.manage", 2]);
    expect(entry.when!(vmOf())).toBe(true);
    expect(entry.when!(vmOf({ clustered: true }))).toBe(false);
    expect(entry.when!(vmOf({ incomplete: true }))).toBe(false);
  });

  it("opens the VM's Settings view from the menu", async () => {
    install(vmOf());
    let closed = false;
    renderWithProviders(<OpenSettings device={HOST} vm={vmOf()} onClose={() => (closed = true)} />);
    await waitFor(() => expect(screen.getByTestId("location").textContent).toBe(`/?vm=${G1}&view=settings`));
    expect(closed).toBe(true);
  });

  it("has a sentence for every refusal code the settings scripts print", () => {
    for (const code of ["memory_rule", "vm_incomplete", "already_latest", "has_checkpoints", "metering_off"]) expect(HYPERV_REFUSALS[code]).toBeTruthy();
  });

  it("leaves the slots of the other packages for them to fill", () => {
    expect(Array.isArray(SETTINGS_CARDS)).toBe(true);
  });
});

describe("the memory rules, in the console's words", () => {
  const ok = { dynamic: true, startup: 1024, minimum: 512, maximum: 4096, buffer: 20, priority: 50 };
  it("accepts a range that fits, and a static size", () => {
    expect(memoryProblem(ok)).toBeNull();
    expect(memoryProblem({ ...ok, dynamic: false, minimum: null, maximum: null })).toBeNull();
  });
  it("names what is wrong", () => {
    expect(memoryProblem({ ...ok, startup: null })).toMatch(/whole numbers/);
    expect(memoryProblem({ ...ok, startup: 1025 })).toMatch(/2 MiB/);
    expect(memoryProblem({ ...ok, startup: 16, minimum: 16 })).toMatch(/at least 32/);
    expect(memoryProblem({ ...ok, minimum: 2048 })).toMatch(/minimum cannot be above the startup/);
    expect(memoryProblem({ ...ok, maximum: 512 })).toMatch(/startup size cannot be above the maximum/);
    expect(memoryProblem({ ...ok, buffer: 2 })).toMatch(/buffer/);
    expect(memoryProblem({ ...ok, priority: 101 })).toMatch(/weight/);
  });
});

describe("the Settings view of a VM that is off", () => {
  it("saves a changed note with the VM's name typed, and sends only what changed", async () => {
    const { runs } = await show(vmOf());
    const general = card("General");
    const save = within(general).getByRole("button", { name: "Save" });
    expect(save).toBeDisabled();
    await userEvent.type(within(general).getByLabelText("Notes"), "the web server");
    expect(save).toBeEnabled();
    await userEvent.click(save);
    await confirmWith("Save", "hv-guest-1");
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.params.action).toBe("hyperv.vm_set_general");
    expect(runs[0]!.body).toEqual({ params: { vmId: G1, vmName: "hv-guest-1", notes: "the web server" }, confirm: "hyperv.vm_set_general:hv-guest-1" });
  });

  it("renames and changes the start action in one request", async () => {
    const { runs } = await show(vmOf());
    const general = card("General");
    const name = within(general).getByLabelText("Name");
    await userEvent.clear(name);
    await userEvent.type(name, "web-2");
    await userEvent.selectOptions(within(general).getByLabelText("When the host starts"), "start");
    await userEvent.click(within(general).getByRole("button", { name: "Save" }));
    await confirmWith("Save", "hv-guest-1");
    await waitFor(() => expect(runs).toHaveLength(1));
    expect((runs[0]!.body as { params: unknown }).params).toEqual({ vmId: G1, vmName: "hv-guest-1", newName: "web-2", autoStartAction: "start" });
  });

  it("changes the processor count and the two flags", async () => {
    const { runs } = await show(vmOf());
    const cpu = card("Processor");
    const count = within(cpu).getByLabelText("Processors");
    await userEvent.clear(count);
    await userEvent.type(count, "4");
    await userEvent.click(within(cpu).getByRole("checkbox", { name: /nested virtualization/ }));
    await userEvent.click(within(cpu).getByRole("button", { name: "Save" }));
    await confirmWith("Save", "hv-guest-1");
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.params.action).toBe("hyperv.vm_set_processor");
    expect((runs[0]!.body as { params: unknown }).params).toEqual({ vmId: G1, vmName: "hv-guest-1", count: 4, nested: true });
  });

  it("holds a memory size that Hyper-V would refuse, and says why", async () => {
    await show(vmOf());
    const mem = card("Memory");
    const startup = within(mem).getByLabelText(/Memory \(MiB\)/);
    await userEvent.clear(startup);
    await userEvent.type(startup, "1025");
    expect(within(mem).getByRole("button", { name: "Save" })).toBeDisabled();
    expect(within(mem).getByText("Memory sizes are in steps of 2 MiB.")).toBeInTheDocument();
  });

  it("turns dynamic memory on with its whole range", async () => {
    const { runs } = await show(vmOf());
    const mem = card("Memory");
    await userEvent.click(within(mem).getByRole("checkbox", { name: /Dynamic memory/ }));
    const max = within(mem).getByLabelText(/Maximum/);
    await userEvent.clear(max);
    await userEvent.type(max, "4096");
    await userEvent.click(within(mem).getByRole("button", { name: "Save" }));
    await confirmWith("Save", "hv-guest-1");
    await waitFor(() => expect(runs).toHaveLength(1));
    expect((runs[0]!.body as { params: unknown }).params).toEqual({ vmId: G1, vmName: "hv-guest-1", dynamic: true, minimumMb: 1024, maximumMb: 4096 });
  });

  it("reorders the boot entries and sends the positions", async () => {
    const { runs } = await show(vmOf());
    const fw = card("Firmware and security");
    const first = within(fw).getAllByRole("button", { name: "Move down" })[0]!;
    await userEvent.click(first);
    expect(within(fw).getAllByRole("listitem").map((li) => li.textContent)).toEqual(["1Drive", "2Network"]);
    await userEvent.click(within(fw).getByRole("button", { name: "Save" }));
    await confirmWith("Save", "hv-guest-1");
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.params.action).toBe("hyperv.vm_set_firmware");
    expect((runs[0]!.body as { params: unknown }).params).toEqual({ vmId: G1, vmName: "hv-guest-1", bootOrder: "1,0" });
  });

  it("turns a service off by its GUID, with the name typed", async () => {
    const { runs } = await show(vmOf());
    const row = within(card("Integration services")).getByText("Time Synchronization").closest("li")!;
    await userEvent.click(within(row).getByRole("button", { name: "Turn off" }));
    await confirmWith("Turn off", "hv-guest-1");
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.params.action).toBe("hyperv.vm_integration_set");
    expect(runs[0]!.body).toEqual({ params: { vmId: G1, vmName: "hv-guest-1", serviceId: TIME_SYNC, enabled: false }, confirm: "hyperv.vm_integration_set:hv-guest-1" });
  });

  it("turns metering on with no confirmation, and cannot reset what is off", async () => {
    const { runs } = await show(vmOf());
    const metering = card("Resource metering");
    expect(within(metering).getByRole("button", { name: "Reset the counters" })).toBeDisabled();
    await userEvent.click(within(metering).getByRole("button", { name: "Turn on" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toEqual({ params: { vmId: G1, vmName: "hv-guest-1", mode: "enable" } });
  });

  it("shows a refusal of the host in the dialog, in the table's words", async () => {
    await show(vmOf(), { refuse: { code: "exists", message: "raw" } });
    const general = card("General");
    const name = within(general).getByLabelText("Name");
    await userEvent.clear(name);
    await userEvent.type(name, "taken");
    await userEvent.click(within(general).getByRole("button", { name: "Save" }));
    await confirmWith("Save", "hv-guest-1");
    expect(await within(await screen.findByRole("dialog")).findByText(/Something with that name already exists/)).toBeInTheDocument();
  });

  it("asks for the right to destroy before the TPM can be turned off or the version upgraded", async () => {
    await show(vmOf({ security: { tpm: true, shielded: false } }));
    const fw = card("Firmware and security");
    expect(within(fw).getByRole("button", { name: "Turn off the TPM" })).toBeDisabled();
    expect(within(fw).getByRole("button", { name: "Upgrade to the newest" })).toBeDisabled();
  });
});

describe("the Settings view of a VM that is running", () => {
  const running = () => vmOf({ state: "running" });

  it("disables what needs the VM off, with the sentence, and leaves the live fields open", async () => {
    await show(running());
    const cpu = card("Processor");
    expect(within(cpu).getByLabelText("Processors")).toBeDisabled();
    expect(within(cpu).getByLabelText(/Weight/)).toBeEnabled();
    expect(within(cpu).getByLabelText(/Reserve/)).toBeEnabled();
    expect(within(cpu).getAllByText("Turn the VM off to change this").length).toBeGreaterThan(0);
    const general = card("General");
    expect(within(general).getByLabelText("When the host stops")).toBeDisabled();
    expect(within(general).getByLabelText("Notes")).toBeEnabled();
    expect(within(general).getByLabelText("Name")).toBeEnabled();
    const fw = card("Firmware and security");
    expect(within(fw).getByRole("checkbox", { name: "Secure Boot" })).toBeDisabled();
    expect(within(fw).getAllByRole("button", { name: /Move/ }).every((b) => (b as HTMLButtonElement).disabled)).toBe(true);
    expect(within(fw).getByRole("button", { name: "Turn on the TPM" })).toBeDisabled();
    expect(within(card("Memory")).getByRole("checkbox", { name: /Dynamic memory/ })).toBeDisabled();
  });

  it("keeps a service and metering open while it runs", async () => {
    await show(running());
    expect(within(card("Integration services")).getAllByRole("button", { name: /Turn o/ }).every((b) => !(b as HTMLButtonElement).disabled)).toBe(true);
    expect(within(card("Resource metering")).getByRole("button", { name: "Turn on" })).toBeEnabled();
  });

  it("says what Hyper-V allows in some cases next to a dynamic range", async () => {
    await show(vmOf({ state: "running", memory: { dynamic: true, startup: 1 << 30, minimum: 1 << 29, maximum: 1 << 32, buffer: 20, priority: 50 } }));
    const mem = card("Memory");
    expect(within(mem).getByText(/minimum can only be lowered/)).toBeInTheDocument();
    expect(within(mem).getByText(/maximum can only be raised/)).toBeInTheDocument();
    expect(within(mem).getByLabelText(/Buffer/)).toBeEnabled();
  });
});

describe("what blocks a change", () => {
  it("says a person who may only view cannot save", async () => {
    await show(vmOf(), {}, ["hyperv.view"]);
    expect(screen.getByText("You may view these settings but not change them.")).toBeInTheDocument();
    expect(within(card("General")).getByLabelText("Notes")).toBeDisabled();
  });

  it("blocks every card for an offline computer", async () => {
    await show(vmOf(), { offline: true });
    expect(await screen.findByText("This computer is offline.")).toBeInTheDocument();
    expect(within(card("General")).getByLabelText("Notes")).toBeDisabled();
    expect(within(card("Integration services")).getAllByRole("button", { name: /Turn o/ }).every((b) => (b as HTMLButtonElement).disabled)).toBe(true);
  });

  it("blocks a clustered VM, a shielded VM and a half-made VM, each with its own sentence", async () => {
    for (const [extra, text] of [
      [{ clustered: true }, /clustered/],
      [{ shielded: true }, /shielded/],
      [{ incomplete: true }, /interrupted/],
    ] as const) {
      await show(vmOf(extra));
      expect((await screen.findAllByText(text)).length).toBeGreaterThan(0);
      expect(within(card("General")).getByLabelText("Notes")).toBeDisabled();
      document.body.innerHTML = "";
    }
  });

  it("reports a generation 1 VM as having no Secure Boot or TPM", async () => {
    await show(vmOf({ generation: 1, firmware: { secureBoot: false, template: "", bootOrder: ["ide", "cd"] } }));
    const fw = card("Firmware and security");
    expect(within(fw).getByText(/generation 1 virtual machine/)).toBeInTheDocument();
    expect(within(fw).queryByRole("button", { name: "Turn on the TPM" })).toBeNull();
    expect(within(fw).queryByRole("checkbox", { name: "Secure Boot" })).toBeNull();
  });
});

describe("Rename", () => {
  const open = (vm: VmDetail, opts: Parameters<typeof install>[1] = {}) => {
    const made = install(vm, opts);
    let closed = false;
    renderWithProviders(<RenameVmDialog device={HOST} vm={vm} onClose={() => (closed = true)} />);
    return { ...made, closed: () => closed };
  };
  const type = async (label: RegExp | string, value: string) => {
    const field = screen.getByLabelText(label);
    await userEvent.clear(field);
    if (value !== "") await userEvent.type(field, value.replace(/[[{]/g, "$&$&"));
  };
  const button = () => screen.getByRole("button", { name: "Rename" });

  it("sends only the new name, after the current one is typed", async () => {
    const { runs, closed } = open(vmOf());
    expect(screen.getByText(/folders and files keep their names/)).toBeInTheDocument();
    expect(screen.queryByText(/replica keeps its own name/)).toBeNull();
    await type(/to confirm/, "hv-guest-1");
    expect(button()).toBeDisabled(); // the name is not changed yet
    await type("New name", " web-2 ");
    await userEvent.click(button());
    await waitFor(() => expect(closed()).toBe(true));
    expect(runs.map((r) => [r.params.action, (r.body as { params: unknown }).params])).toEqual([["hyperv.vm_set_general", { vmId: G1, vmName: "hv-guest-1", newName: "web-2" }]]);
  });

  it("says why a name cannot be sent", async () => {
    const { runs } = open(vmOf({ replicationHealth: "normal" }));
    expect(screen.getByText(/replica keeps its own name/)).toBeInTheDocument();
    await type(/to confirm/, "hv-guest-1");
    for (const bad of ["", "a/b", "x*", "[1]"]) {
      await type("New name", bad);
      expect(screen.getByText(nameProblem(bad)!)).toBeInTheDocument();
      expect(button()).toBeDisabled();
    }
    expect(nameProblem("a\u0007b")).toMatch(/control/);
    expect(runs).toHaveLength(0);
  });

  it("keeps the dialog open with the refusal's sentence", async () => {
    const { closed } = open(vmOf(), { refuse: { code: "exists", message: "taken" } });
    await type("New name", "web-2");
    await type(/to confirm/, "hv-guest-1");
    await userEvent.click(button());
    expect(await screen.findByText(/already exists/)).toBeInTheDocument();
    expect(closed()).toBe(false);
  });
});
