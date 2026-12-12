import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { HYPERV_REFUSALS } from "../refusals";
import { VM_TOOLBAR } from "../vmRegistry";
import { CreateWizard } from "./CreateWizard";
import { buildRequest, initialState, nameProblem, pathProblem, problems, writesDisk, type CreateState } from "./createModel";

// The New VM wizard (ADR-0099 section 4, WP-C): the model's checks and request, then the five steps against a fake host.

const OP = "0b1a52e8-2f4c-4a93-8d6e-5d0c8ac4b0a1";
const named = (extra: Partial<CreateState> = {}): CreateState => ({ ...initialState("D:\\VMs"), name: "web-01", ...extra });

describe("the request the wizard sends", () => {
  it("is valid with only a name, and sends the defaults of a working machine", () => {
    expect(problems(initialState())).toEqual({ name: "Give the machine a name." });
    expect(problems(named())).toEqual({});
    expect(buildRequest(named(), OP)).toEqual({
      opId: OP, name: "web-01", generation: 2, path: "D:\\VMs", cpuCount: 2, memoryStartupMB: 2048, diskMode: "new", diskType: "dynamic", diskSizeGB: 80,
      secureBoot: true, secureBootTemplate: "MicrosoftWindows", start: false,
    });
  });

  it("leaves Secure Boot and the TPM out for generation 1, and the template out when Secure Boot is off", () => {
    const g1 = buildRequest(named({ generation: 1, secureBoot: true, tpm: true }), OP);
    expect(g1).not.toHaveProperty("secureBoot");
    expect(g1).not.toHaveProperty("tpm");
    expect(g1).not.toHaveProperty("secureBootTemplate");
    const off = buildRequest(named({ secureBoot: false, tpm: true }), OP);
    expect(off.secureBoot).toBe(false);
    expect(off).not.toHaveProperty("secureBootTemplate");
    expect(off.tpm).toBe(true);
  });

  it("sends what each disk mode needs and nothing of the others", () => {
    const base = { diskPath: "", parentPath: "D:\\T\\p.vhdx", sourcePath: "D:\\T\\s.vhdx" };
    expect(buildRequest(named({ diskMode: "none", ...base }), OP)).toMatchObject({ diskMode: "none" });
    expect(buildRequest(named({ diskMode: "none", ...base, diskPath: "D:\\x.vhdx" }), OP)).not.toHaveProperty("diskPath");
    expect(buildRequest(named({ diskMode: "existing", diskPath: "D:\\Disks\\a.vhdx" }), OP)).toMatchObject({ diskMode: "existing", diskPath: "D:\\Disks\\a.vhdx" });
    const diff = buildRequest(named({ diskMode: "differencing", ...base }), OP);
    expect(diff).toMatchObject({ diskMode: "differencing", parentPath: "D:\\T\\p.vhdx" });
    expect(diff).not.toHaveProperty("sourcePath");
    expect(diff).not.toHaveProperty("diskSizeGB");
    const copy = buildRequest(named({ diskMode: "copy", ...base }), OP);
    expect(copy).toMatchObject({ diskMode: "copy", sourcePath: "D:\\T\\s.vhdx" });
    expect(copy).not.toHaveProperty("parentPath");
  });

  it("sends the switch and the VLAN only together, the ISO when there is one, and dynamic memory as three numbers", () => {
    const r = buildRequest(named({ switchId: "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf", vlanId: 10, isoPath: "D:\\ISO\\a.iso", dynamic: true, minMB: 512, maxMB: 8192, start: true }), OP);
    expect(r).toMatchObject({ switchId: "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf", vlanId: 10, isoPath: "D:\\ISO\\a.iso", memoryDynamic: true, memoryMinMB: 512, memoryMaxMB: 8192, start: true });
    const none = buildRequest(named({ vlanId: 10 }), OP);
    expect(none).not.toHaveProperty("vlanId");
    expect(none).not.toHaveProperty("switchId");
    expect(none).not.toHaveProperty("memoryDynamic");
    expect(buildRequest({ ...named(), folder: "" }, OP)).not.toHaveProperty("path");
  });

  it("refuses what the server refuses, with the field's own sentence", () => {
    expect(nameProblem("")).toMatch(/Give the machine a name/);
    expect(nameProblem(" web")).toMatch(/start or end with a space/);
    expect(nameProblem("a*b")).toMatch(/must not contain/);
    expect(nameProblem("a\u0001b")).toMatch(/control/);
    expect(nameProblem("x".repeat(101))).toMatch(/at most 100/);
    expect(nameProblem("Web 01 (prod)")).toBe("");
    expect(pathProblem("VMs")).toMatch(/absolute path/);
    expect(pathProblem("D:\\a\\..\\b")).toMatch(/\. or \.\./);
    expect(pathProblem("D:\\a?b")).toMatch(/must not contain/);
    expect(pathProblem("D:\\VMs\\web")).toBe("");
    expect(problems(named({ cpuCount: 0 })).cpuCount).toBeTruthy();
    expect(problems(named({ cpuCount: Number.NaN })).cpuCount).toBeTruthy();
    expect(problems(named({ cpuCount: 241 })).cpuCount).toBeTruthy();
    expect(problems(named({ memoryMB: 31 })).memoryMB).toMatch(/at least 32/);
    expect(problems(named({ memoryMB: 2049 })).memoryMB).toMatch(/multiple of 2/);
    expect(problems(named({ dynamic: true, minMB: 4096, maxMB: 8192 })).minMB).toMatch(/above the startup/);
    expect(problems(named({ dynamic: true, minMB: 512, maxMB: 1024 })).maxMB).toMatch(/below the startup/);
    expect(problems(named({ diskSizeGB: 0 })).diskSizeGB).toBeTruthy();
    expect(problems(named({ diskMode: "existing" })).diskPath).toMatch(/Choose the disk/);
    expect(problems(named({ diskMode: "existing", diskPath: "D:\\a.txt" })).diskPath).toMatch(/\.vhdx or \.vhd/);
    expect(problems(named({ diskMode: "existing", diskPath: "D:\\a.vhd" })).diskPath).toMatch(/generation 2/);
    expect(problems(named({ generation: 1, diskMode: "existing", diskPath: "D:\\a.vhd" }))).toEqual({});
    expect(problems(named({ diskMode: "differencing" })).parentPath).toMatch(/parent/);
    expect(problems(named({ diskMode: "copy" })).sourcePath).toMatch(/disk to copy/);
    expect(problems(named({ isoPath: "D:\\a.vhdx" })).isoPath).toMatch(/\.iso/);
    expect(problems(named({ isoPath: "a.iso" })).isoPath).toMatch(/absolute/);
    expect(problems(named({ vlanId: 4095 })).vlanId).toBeTruthy();
    expect(problems(named({ folder: "VMs" })).folder).toMatch(/absolute/);
  });

  it("says a disk is written in full for a fixed or a copied one only", () => {
    expect(writesDisk(named())).toBe(false);
    expect(writesDisk(named({ diskType: "fixed" }))).toBe(true);
    expect(writesDisk(named({ diskMode: "copy" }))).toBe(true);
    expect(writesDisk(named({ diskMode: "differencing" }))).toBe(false);
  });
});

describe("the registry and the sentences", () => {
  it("adds New VM to the toolbar for who may manage Hyper-V", () => {
    const line = VM_TOOLBAR.find((a) => a.key === "new_vm");
    expect(line).toMatchObject({ label: "New VM", permission: "hyperv.manage" });
  });
  it("has a sentence for each refusal the create script prints", () => {
    for (const code of ["vhd_busy", "switch_missing", "iso_missing", "parent_missing"]) expect(HYPERV_REFUSALS[code]).toBeTruthy();
  });
});

const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });
const SESSION = sessionView({ isSuperAdmin: false, permissions: ["hyperv.view", "hyperv.operate", "hyperv.manage"] });
const SWITCH = "d877a5f1-6a43-4f6b-9a5d-0c9d49d5fe11";
const STATUS = { serviceState: "running", tools: "present", supported: true, host: { vmPath: "D:\\VMs", vhdPath: "D:\\VMs" }, counts: { total: 0 }, volumes: [] };
const SWITCHES = { switches: [{ id: SWITCH, name: "Internal", type: "internal", boundAdapter: "", allowManagementOS: true, vmCount: 0, notes: "", embeddedTeaming: false }], adapters: [], clusterNode: false };

function install(refuse?: { code: string; message: string }) {
  const posts: FakeRequest[] = [];
  const api = installFakeApi({
    ...baseRoutes(SESSION),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
      ok({ action: req.params.action, takenAt: "2026-12-12T10:00:00Z", stale: false, data: req.params.action === "hyperv.status" ? STATUS : SWITCHES, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      posts.push(req);
      return ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-12-12T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) =>
      ok({
        runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-12-12T10:00:01Z",
        ...(refuse ? { ok: false, failure: refuse } : { ok: true, data: { opId: OP, jobId: null, state: "running", revision: 1, epoch: 1, alreadyStarted: false } }),
      }),
  } as Parameters<typeof installFakeApi>[0]);
  return { api, posts };
}

const params = (r: FakeRequest) => (r.body as { params: Record<string, unknown>; confirm?: string }).params;

async function open() {
  let closed = 0;
  renderWithProviders(<CreateWizard device={HOST} onClose={() => closed++} />, "/devices/d1?tab=hyperv&section=machines");
  const dialog = await screen.findByRole("dialog");
  return { dialog, closed: () => closed };
}

describe("the New VM wizard", () => {
  it("creates a machine in one click from the first step, with no confirmation, and goes to Tasks", async () => {
    const { posts } = install();
    const { dialog, closed } = await open();
    expect(within(dialog).getByText(/Step 1 of 5: Name and generation/)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByRole("textbox", { name: /Name/ }), "web-01");
    // the host's own folder fills in once it is read
    await waitFor(() => expect(within(dialog).getByDisplayValue("D:\\VMs")).toBeInTheDocument());
    await userEvent.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]!.params.action).toBe("hyperv.vm_create");
    expect((posts[0]!.body as { confirm?: string }).confirm).toBeUndefined();
    expect(params(posts[0]!)).toMatchObject({ name: "web-01", generation: 2, path: "D:\\VMs", cpuCount: 2, memoryStartupMB: 2048, diskMode: "new", diskType: "dynamic", diskSizeGB: 80, start: false });
    expect(params(posts[0]!).opId).toMatch(/^[0-9a-f-]{36}$/);
    await waitFor(() => expect(closed()).toBe(1));
    expect(screen.getByTestId("location")).toHaveTextContent("section=tasks");
    expect(screen.getByText(/web-01 is being created/)).toBeInTheDocument();
  });

  it("does not send a request with no name: it says so on the first step", async () => {
    const { posts } = install();
    const { dialog } = await open();
    await userEvent.click(within(dialog).getByRole("button", { name: "Create" }));
    expect(await within(dialog).findByText("Give the machine a name.")).toBeInTheDocument();
    expect(posts).toHaveLength(0);
  });

  it("goes through the five steps, and puts a mistake on a later step in front of the person", async () => {
    const { posts } = install();
    const { dialog } = await open();
    await userEvent.type(within(dialog).getByRole("textbox", { name: /Name/ }), "web-01");
    await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    expect(within(dialog).getByText(/Step 2 of 5: CPU and memory/)).toBeInTheDocument();
    const cpu = within(dialog).getByLabelText("Processors");
    await userEvent.clear(cpu);
    await userEvent.type(cpu, "0");
    await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    expect(within(dialog).getByText("Use 1 to 240 processors.")).toBeInTheDocument();
    await userEvent.clear(cpu);
    await userEvent.type(cpu, "4");
    await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    expect(within(dialog).getByText(/Step 3 of 5: Disk/)).toBeInTheDocument();
    await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    expect(within(dialog).getByText(/Step 4 of 5: Network and ISO/)).toBeInTheDocument();
    await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    expect(within(dialog).getByText(/Step 5 of 5/)).toBeInTheDocument();
    expect(within(dialog).queryByRole("button", { name: "Next" })).toBeNull();
    // the review lists what will be made
    expect(within(dialog).getByText("web-01")).toBeInTheDocument();
    await userEvent.click(within(dialog).getByRole("button", { name: "Back" }));
    expect(within(dialog).getByText(/Step 4 of 5/)).toBeInTheDocument();
    // a value that a later change makes wrong: a .vhd disk is right for generation 1 and wrong for generation 2; Create opens the step that has it
    for (let i = 0; i < 3; i++) await userEvent.click(within(dialog).getByRole("button", { name: "Back" }));
    await userEvent.click(within(dialog).getByRole("radio", { name: "Generation 1" }));
    await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    await userEvent.selectOptions(within(dialog).getByLabelText("Disk"), "existing");
    await userEvent.type(within(dialog).getByLabelText("Disk file"), "D:\\Disks\\old.vhd");
    await userEvent.click(within(dialog).getByRole("button", { name: "Back" }));
    await userEvent.click(within(dialog).getByRole("button", { name: "Back" }));
    await userEvent.click(within(dialog).getByRole("radio", { name: "Generation 2" }));
    await userEvent.click(within(dialog).getByRole("button", { name: "Create" }));
    expect(await within(dialog).findByText("A generation 2 machine needs a .vhdx disk.")).toBeInTheDocument();
    expect(within(dialog).getByText(/Step 3 of 5: Disk/)).toBeInTheDocument();
    expect(posts).toHaveLength(0);
  });

  it("hides Secure Boot and the TPM for generation 1, and shows the template for generation 2", async () => {
    install();
    const { dialog } = await open();
    await userEvent.type(within(dialog).getByRole("textbox", { name: /Name/ }), "old-01");
    for (let i = 0; i < 4; i++) await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    expect(within(dialog).getByRole("checkbox", { name: /Secure Boot/ })).toBeChecked();
    expect(within(dialog).getByRole("checkbox", { name: /Virtual TPM/ })).not.toBeChecked();
    expect(within(dialog).getByLabelText("Secure Boot template")).toBeInTheDocument();
    for (let i = 0; i < 4; i++) await userEvent.click(within(dialog).getByRole("button", { name: "Back" }));
    await userEvent.click(within(dialog).getByRole("radio", { name: "Generation 1" }));
    for (let i = 0; i < 4; i++) await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    expect(within(dialog).queryByRole("checkbox", { name: /Secure Boot/ })).toBeNull();
    expect(within(dialog).queryByRole("checkbox", { name: /Virtual TPM/ })).toBeNull();
    expect(within(dialog).getByRole("checkbox", { name: /Start it when it is made/ })).toBeInTheDocument();
  });

  it("tells the person a fixed or copied disk takes a while and is followed in Tasks", async () => {
    install();
    const { dialog } = await open();
    await userEvent.type(within(dialog).getByRole("textbox", { name: /Name/ }), "big-01");
    await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    expect(within(dialog).queryByText(/takes a while to write/)).toBeNull();
    await userEvent.selectOptions(within(dialog).getByLabelText("Type"), "fixed");
    expect(within(dialog).getByText(/takes a while to write.*Tasks/)).toBeInTheDocument();
    await userEvent.selectOptions(within(dialog).getByLabelText("Type"), "dynamic");
    expect(within(dialog).queryByText(/takes a while to write/)).toBeNull();
    await userEvent.selectOptions(within(dialog).getByLabelText("Disk"), "copy");
    expect(within(dialog).getByText(/takes a while to write/)).toBeInTheDocument();
    expect(within(dialog).getByLabelText("Disk to copy")).toBeInTheDocument();
  });

  it("sends the switch and the ISO the person chose", async () => {
    const { posts } = install();
    const { dialog } = await open();
    await userEvent.type(within(dialog).getByRole("textbox", { name: /Name/ }), "net-01");
    for (let i = 0; i < 3; i++) await userEvent.click(within(dialog).getByRole("button", { name: "Next" }));
    await waitFor(() => expect(within(dialog).getByRole("option", { name: "Internal (internal)" })).toBeInTheDocument());
    await userEvent.selectOptions(within(dialog).getByLabelText("Network"), SWITCH);
    const vlan = within(dialog).getByLabelText(/VLAN ID/);
    await userEvent.clear(vlan);
    await userEvent.type(vlan, "10");
    await userEvent.type(within(dialog).getByLabelText(/Installation ISO/), "D:\\ISO\\ubuntu.iso");
    await userEvent.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(params(posts[0]!)).toMatchObject({ switchId: SWITCH, vlanId: 10, isoPath: "D:\\ISO\\ubuntu.iso" });
  });

  it("says a refusal in plain words, keeps the dialog open and uses a new operation ID for the next try", async () => {
    install({ code: "iso_missing", message: "raw text" });
    const { dialog, closed } = await open();
    await userEvent.type(within(dialog).getByRole("textbox", { name: /Name/ }), "web-01");
    await userEvent.click(within(dialog).getByRole("button", { name: "Create" }));
    expect(await within(dialog).findByText(HYPERV_REFUSALS.iso_missing!)).toBeInTheDocument();
    expect(closed()).toBe(0);
  });

  it("uses a new operation ID after a refusal", async () => {
    const { posts } = install({ code: "exists", message: "raw text" });
    const { dialog } = await open();
    await userEvent.type(within(dialog).getByRole("textbox", { name: /Name/ }), "web-01");
    await userEvent.click(within(dialog).getByRole("button", { name: "Create" }));
    await within(dialog).findByText(HYPERV_REFUSALS.exists!);
    await userEvent.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(posts).toHaveLength(2));
    expect(params(posts[0]!).opId).not.toBe(params(posts[1]!).opId);
  });
});
