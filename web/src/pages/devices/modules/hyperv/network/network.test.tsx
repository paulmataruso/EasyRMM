import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { Device, Permission } from "../../../../../api/types";
import { HYPERV_REFUSALS } from "../refusals";
import { HYPERV_SECTIONS } from "../sections";
import { SETTINGS_CARDS } from "../settings/cards";
import type { VmDetail, VmRow } from "../types";
import { VM_ACTIONS, vmActions } from "../vmRegistry";
import { macProblem, nicAddBlock, nicChangeBlock, vlanProblem } from "./nicRules";
import { nameProblem, type HvSwitchList } from "./switches";
import { SwitchesSection } from "./SwitchesSection";
import { VmNetworkCard } from "./VmNetworkCard";

// WP-N: the switches and a VM's adapters (ADR-0099 sections 4 and 9, brief 5).

const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });
const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const NIC = "5a2f0c3e-7b1d-4c58-8f19-6a9b0e1d2c3f";
const PRIVATE = "0f6c1b0a-5d0e-4a4e-9a8e-1f2d3c4b5a69";
const BUSY = "9d2e7f10-3b64-4d0a-8a55-71c0be4a6f22";
const EXTERNAL = "c08cb7b8-9b3a-4e8c-9b62-3a6c8f5d7e01";

const sw = (id: string, name: string, type: string, extra: Record<string, unknown> = {}) => ({
  id, name, type, boundAdapter: "", allowManagementOS: false, vmCount: 0, notes: "", embeddedTeaming: false, ...extra,
});
const LIST: HvSwitchList = {
  switches: [
    sw(PRIVATE, "Isolated", "private", { notes: "lab only" }),
    sw(BUSY, "Servers", "internal", { vmCount: 2 }),
    sw(EXTERNAL, "LAN", "external", { boundAdapter: "Intel(R) Ethernet", allowManagementOS: true, vmCount: 3 }),
  ],
  adapters: [{ id: "6b1f", name: "Ethernet", description: "Intel(R) Ethernet", linkState: "up" }],
  clusterNode: false,
};
const row = (extra: Partial<VmRow> = {}): VmRow => ({
  id: G1, name: "hv-guest-1", state: "running", generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0,
  memoryStartup: 1 << 30, dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false,
  incomplete: false, busy: false, biosSerial: "", macs: [], ...extra,
});
const detail = (extra: Partial<VmDetail> = {}): VmDetail =>
  ({
    ...row(), notes: "", path: "", checkpointPath: "", smartPagingPath: "", autoStartAction: "", autoStartDelay: 0, autoStopAction: "", checkpointType: "",
    processor: null, memory: null, firmware: null, security: { tpm: false, shielded: false }, disks: [], dvds: [],
    adapters: [{ id: NIC, name: "Network Adapter", switchId: PRIVATE, switchName: "Isolated", connected: true, mac: "00:15:5d:01:02:03", dynamicMac: true, vlanMode: "untagged", vlanId: 0, ips: [] }],
    integrationServices: [], metering: false, replication: { state: "disabled", mode: "none", health: "not_applicable" }, checkpointCount: 0, parentCheckpointId: "",
    shielded: false, job: null, ...extra,
  }) as VmDetail;

const MANAGER: Permission[] = ["hyperv.view", "hyperv.manage", "hyperv.destroy"];
const session = (permissions: Permission[]) => sessionView({ isSuperAdmin: false, permissions });

function install(permissions: Permission[], list: HvSwitchList = LIST, offline = false, refuse?: { code: string; message: string }, changes: unknown[] = []) {
  const runs: FakeRequest[] = [];
  installFakeApi({
    ...baseRoutes(session(permissions)),
    "GET /devices/:id/changes": () => ok({ changes }),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
      ok({ action: req.params.action, takenAt: "2026-12-05T10:00:00Z", stale: false, data: list, refreshing: false, offline }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs.push(req);
      return ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-12-05T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) =>
      refuse
        ? ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: false, failure: refuse })
        : ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: true, data: { done: true } }),
  } as Parameters<typeof installFakeApi>[0]);
  return runs;
}

describe("the rules an adapter dialog checks", () => {
  it("holds a VLAN number to 1 to 4094", () => {
    for (const ok of ["1", "20", "4094", " 7 "]) expect(vlanProblem(ok)).toBeNull();
    for (const bad of ["", "0", "4095", "-1", "1.5", "ten", "00001"]) expect(vlanProblem(bad)).not.toBeNull();
  });

  it("holds a static MAC to twelve hex digits, a unicast address and not all zeros", () => {
    for (const ok of ["00:15:5D:01:02:03", "00-15-5d-01-02-03", "00155d010203", "02:00:00:00:00:01"]) expect(macProblem(ok)).toBeNull();
    for (const bad of ["", "00:15:5D:01:02", "00:15:5D:01:02:0G", "01:00:5E:00:00:01", "00:00:00:00:00:00"]) expect(macProblem(bad)).not.toBeNull();
  });

  it("refuses a name a cmdlet could read as a pattern or a path", () => {
    expect(nameProblem("Lab 1")).toBeNull();
    for (const bad of ["", " a", "a ", "a*", "a?b", "a[b]", "a\\b", "a/b", "a:b", 'a"b', "a<b", "a|b", "a`b"]) expect(nameProblem(bad)).not.toBeNull();
  });

  it("adds and removes an adapter on a Generation 2 VM that is off or running, and on a Generation 1 VM only when off", () => {
    expect(nicAddBlock(row({ state: "running" }))).toBeNull();
    expect(nicAddBlock(row({ state: "off" }))).toBeNull();
    expect(nicAddBlock(row({ state: "paused" }))).not.toBeNull();
    expect(nicAddBlock(row({ state: "saved" }))).not.toBeNull();
    expect(nicAddBlock(row({ generation: 1, state: "running" }))).toBe("Turn the VM off to change this");
    expect(nicAddBlock(row({ generation: 1, state: "off" }))).toBeNull();
    expect(nicAddBlock(row({ clustered: true }))).toMatch(/Failover Cluster Manager/);
    expect(nicChangeBlock(row({ generation: 1, state: "running" }))).toBeNull();
    expect(nicChangeBlock(row({ state: "paused" }))).not.toBeNull();
  });
});

describe("what the package adds to the tab", () => {
  it("adds the Switches section, one VM menu entry and the Network card", () => {
    const section = HYPERV_SECTIONS.find((s) => s.id === "switches");
    expect(section).toMatchObject({ label: "Switches", permission: "hyperv.view" });
    expect(SETTINGS_CARDS.map((c) => c.id)).toContain("network");
    const keys = (vm: VmRow, can: (p: Permission) => boolean) => vmActions(vm, can, VM_ACTIONS).map((a) => a.key);
    expect(keys(row(), () => true)).toContain("nic_add");
    expect(keys(row(), (p) => p === "hyperv.view")).not.toContain("nic_add");
    expect(keys(row({ clustered: true }), () => true)).not.toContain("nic_add");
    const add = VM_ACTIONS.find((a) => a.key === "nic_add")!;
    expect(add.tier).toBe(2);
    expect(add.unavailable?.(row({ generation: 1, state: "running" }), HOST)).toBe("Turn the VM off to change this");
    expect(add.unavailable?.(row({ state: "running" }), HOST)).toBeNull();
  });

  it("has a sentence for each refusal a switch or adapter script prints, and sends a plain action on an External switch to its own", () => {
    for (const code of [
      "switch_renamed", "switch_missing", "switch_in_use", "external_switch", "external_type_change", "clustered_host", "not_external", "adapter_missing", "adapter_in_use",
      "nic_teamed", "management_vlan", "management_dhcp", "management_os_off", "reach_unknown", "reached_over_nic", "revert_pending", "revert_unavailable", "change_failed",
    ])
      expect(HYPERV_REFUSALS[code]).toBeTruthy();
    expect(HYPERV_REFUSALS.external_switch).toMatch(/own action/);
    expect(HYPERV_REFUSALS.external_type_change).toMatch(/own action/);
    expect(HYPERV_REFUSALS.reached_over_nic).toMatch(/Nothing was changed/);
  });
});

describe("the Switches section", () => {
  it("lists each switch with its type and the virtual machines on it, and says an External one is changed behind a timer", async () => {
    install(MANAGER);
    renderWithProviders(<SwitchesSection device={HOST} />);
    expect(await screen.findByText("Isolated")).toBeInTheDocument();
    const lan = screen.getByText("LAN").closest("tr")!;
    expect(within(lan).getByText("External")).toBeInTheDocument();
    expect(within(lan).getByText(/Intel\(R\) Ethernet/)).toBeInTheDocument();
    expect(within(lan).getByText(/Shared with this computer/)).toBeInTheDocument();
    expect(screen.getByText("Servers").closest("tr")!).toHaveTextContent("2");
    expect(screen.getAllByText(/changed behind a timer/).length).toBeGreaterThan(0);
    // Every row has an action menu, the External one with its own actions; an External switch can be made too.
    expect(within(lan).getByRole("button", { name: "Actions for LAN" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Actions for Isolated" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Create external switch" })).toBeEnabled();
    expect(screen.getByText("Physical network adapters")).toBeInTheDocument();
  });

  it("creates an External switch behind a timer: the adapter by ID, a window of 3 to 5 minutes, the name typed, and a step-up the server asks for", async () => {
    install(MANAGER);
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Isolated");
    await userEvent.click(screen.getByRole("button", { name: "Create external switch" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText("The change goes back by itself")).toBeInTheDocument();
    const create = within(dialog).getByRole("button", { name: "Create and start the timer" });
    expect(create).toBeDisabled();
    // The adapter the LAN switch holds is not offered; the window is 3, 4 or 5 minutes.
    expect(within(dialog).queryByRole("option", { name: /Intel\(R\) Ethernet/ })).toBeNull();
    expect(within(dialog).getAllByRole("option").map((o) => o.textContent)).toEqual(expect.arrayContaining(["3 minutes", "4 minutes", "5 minutes"]));
    expect(within(dialog).queryByRole("option", { name: "10 minutes" })).toBeNull();
    await userEvent.type(within(dialog).getByLabelText(/^Name/), "Lab LAN");
    await userEvent.type(within(dialog).getByLabelText(/Type the name/), "Lab LAN");
    expect(create).toBeDisabled();
  });

  it("offers a spare adapter, and sends the typed confirmation of the tier 3 action with the opId and the window", async () => {
    const runs = install(MANAGER, { ...LIST, adapters: [...LIST.adapters, { id: "{7c2f}", name: "Ethernet 2", description: "Spare NIC", linkState: "up" }] });
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Isolated");
    await userEvent.click(screen.getByRole("button", { name: "Create external switch" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText(/^Name/), "Lab LAN");
    await userEvent.selectOptions(within(dialog).getByLabelText(/^Network adapter/), "{7c2f}");
    await userEvent.selectOptions(within(dialog).getByLabelText("Time to keep it"), "300");
    await userEvent.type(within(dialog).getByLabelText(/Type the name/), "Lab LAN");
    await userEvent.click(within(dialog).getByRole("button", { name: "Create and start the timer" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.params.action).toBe("hyperv.switch_external_create");
    const body = runs[0]!.body as { params: Record<string, unknown>; confirm: string };
    expect(body.confirm).toBe("hyperv.switch_external_create:Lab LAN");
    expect(body.params).toMatchObject({ name: "Lab LAN", adapterId: "{7c2f}", windowSeconds: 300 });
    expect(String(body.params.opId)).toMatch(/^[0-9a-f-]{36}$/);
  });

  it("changes and removes an External switch with its own actions, the name typed", async () => {
    const runs = install(MANAGER);
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("LAN");
    await userEvent.click(screen.getByRole("button", { name: "Actions for LAN" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Change" }));
    let dialog = await screen.findByRole("dialog");
    await userEvent.clear(within(dialog).getByLabelText(/^Name/));
    await userEvent.type(within(dialog).getByLabelText(/^Name/), "Core LAN");
    await userEvent.type(within(dialog).getByLabelText(/Type the name/), "LAN");
    await userEvent.click(within(dialog).getByRole("button", { name: "Change and start the timer" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.params.action).toBe("hyperv.switch_external_set");
    expect((runs[0]!.body as { confirm: string }).confirm).toBe("hyperv.switch_external_set:LAN");
    expect((runs[0]!.body as { params: Record<string, unknown> }).params).toMatchObject({ switchId: EXTERNAL, switchName: "LAN", newName: "Core LAN", windowSeconds: 180 });
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());

    await userEvent.click(screen.getByRole("button", { name: "Actions for LAN" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Remove" }));
    dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "LAN");
    await userEvent.click(within(dialog).getByRole("button", { name: "Remove and start the timer" }));
    await waitFor(() => expect(runs).toHaveLength(2));
    expect(runs[1]!.params.action).toBe("hyperv.switch_external_remove");
    expect((runs[1]!.body as { confirm: string }).confirm).toBe("hyperv.switch_external_remove:LAN");
  });

  it("binds a private switch to an adapter with the External set action, and lets nothing else change while a change waits to be kept", async () => {
    const open = [{ id: "c1", deviceId: "d1", module: "hyperv_switch", kind: "manual", status: "armed", open: true, windowSeconds: 180, armedAt: "2026-12-05T10:00:00Z", deadline: new Date(Date.now() + 120_000).toISOString(), keepJobId: null, alreadyReverted: false, createdAt: "2026-12-05T10:00:00Z", keptAt: null, closedAt: null, hostState: null }];
    install(MANAGER, { ...LIST, adapters: [...LIST.adapters, { id: "{7c2f}", name: "Ethernet 2", description: "Spare NIC", linkState: "up" }] }, false, undefined, open);
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Isolated");
    // the banner of the open change: a keep the person must choose, and a countdown
    expect(await screen.findByText("A change to a Hyper-V virtual switch is waiting to be kept")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Keep the change" })).toBeEnabled();
    expect(screen.getByText(/Check that this computer still answers/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Create external switch" })).toBeDisabled();
    await userEvent.click(screen.getByRole("button", { name: "Actions for Isolated" }));
    expect(await screen.findByRole("menuitem", { name: /Bind to a network adapter \(a switch change is waiting to be kept\)/ })).toHaveAttribute("aria-disabled", "true");
  });

  it("says reverted, unconfirmed when the time is up, and offers no keep", async () => {
    const lapsed = [{ id: "c1", deviceId: "d1", module: "hyperv_switch", kind: "manual", status: "armed", open: true, windowSeconds: 180, armedAt: "2026-12-05T10:00:00Z", deadline: new Date(Date.now() - 5_000).toISOString(), keepJobId: null, alreadyReverted: false, createdAt: "2026-12-05T10:00:00Z", keptAt: null, closedAt: null, hostState: null }];
    install(MANAGER, LIST, false, undefined, lapsed);
    renderWithProviders(<SwitchesSection device={HOST} />);
    expect(await screen.findByText(/has reverted, unconfirmed/)).toBeInTheDocument();
    expect(screen.getByTestId("revert-unconfirmed")).toHaveTextContent(/not counted as kept/);
    expect(screen.queryByRole("button", { name: "Keep the change" })).toBeNull();
  });

  it("offers no Create button to someone who may only view, and no menu", async () => {
    install(["hyperv.view"]);
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Isolated");
    expect(screen.queryByRole("button", { name: "Create switch" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Actions for Isolated" })).toBeNull();
  });

  it("disables Create while the computer is offline, with the reason", async () => {
    install(MANAGER, LIST, true);
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Isolated");
    const create = screen.getByRole("button", { name: "Create switch" });
    expect(create).toBeDisabled();
    expect(create).toHaveAttribute("title", "This computer is offline.");
  });

  it("says what to do on a host with no switch, and warns on a cluster node", async () => {
    install(MANAGER, { switches: [], adapters: [], clusterNode: true });
    renderWithProviders(<SwitchesSection device={HOST} />);
    expect(await screen.findByText("No virtual switches on this host yet")).toBeInTheDocument();
    expect(screen.getByText(/same name on every node/)).toBeInTheDocument();
  });

  it("creates a private switch with a name and notes, with no typed confirmation", async () => {
    const runs = install(MANAGER);
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Isolated");
    await userEvent.click(screen.getByRole("button", { name: "Create switch" }));
    const dialog = await screen.findByRole("dialog");
    const create = within(dialog).getByRole("button", { name: "Create" });
    expect(create).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Name/), "a*");
    expect(within(dialog).getByText(/must not contain/)).toBeInTheDocument();
    expect(create).toBeDisabled();
    await userEvent.clear(within(dialog).getByLabelText(/Name/));
    await userEvent.type(within(dialog).getByLabelText(/Name/), "Lab 2");
    await userEvent.selectOptions(within(dialog).getByLabelText("Type"), "internal");
    await userEvent.type(within(dialog).getByLabelText("Notes"), "  for the lab ");
    await userEvent.click(create);
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.params.action).toBe("hyperv.switch_create");
    expect(runs[0]!.body).toEqual({ params: { name: "Lab 2", switchType: "internal", notes: "for the lab" } });
  });

  it("changes a switch: only what changed is sent, and its name is typed to confirm", async () => {
    const runs = install(MANAGER);
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Isolated");
    await userEvent.click(screen.getByRole("button", { name: "Actions for Isolated" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Change" }));
    const dialog = await screen.findByRole("dialog");
    const save = within(dialog).getByRole("button", { name: "Save" });
    expect(save).toBeDisabled();
    await userEvent.selectOptions(within(dialog).getByLabelText("Type"), "internal");
    expect(within(dialog).getByText(/can talk to the virtual machines on it/)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByLabelText(/Type the name/), "Isolated");
    await userEvent.click(save);
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toEqual({ params: { switchId: PRIVATE, switchName: "Isolated", switchType: "internal" }, confirm: "hyperv.switch_set:Isolated" });
  });

  it("will not remove a switch that virtual machines are on, and says how many", async () => {
    const runs = install(MANAGER);
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Servers");
    await userEvent.click(screen.getByRole("button", { name: "Actions for Servers" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Remove" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/2 virtual machines have an adapter on this switch/)).toBeInTheDocument();
    expect(within(dialog).queryByRole("button", { name: "Remove" })).toBeNull();
    expect(runs).toHaveLength(0);
  });

  it("removes an unused switch after its name is typed, with the step-up the console asks for by itself", async () => {
    const runs = install(MANAGER);
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Isolated");
    await userEvent.click(screen.getByRole("button", { name: "Actions for Isolated" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Remove" }));
    const dialog = await screen.findByRole("dialog");
    const remove = within(dialog).getByRole("button", { name: "Remove" });
    expect(remove).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox"), "Isolated");
    await userEvent.click(remove);
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toEqual({ params: { switchId: PRIVATE, switchName: "Isolated" }, confirm: "hyperv.switch_remove:Isolated" });
  });

  it("shows a refusal as the sentence of the refusal table", async () => {
    install(MANAGER, LIST, false, { code: "exists", message: "raw text" });
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Isolated");
    await userEvent.click(screen.getByRole("button", { name: "Create switch" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText(/Name/), "Isolated");
    await userEvent.click(within(dialog).getByRole("button", { name: "Create" }));
    expect(await within(dialog).findByText(/Something with that name already exists/)).toBeInTheDocument();
  });

  it("offers a Technician (manage, not destroy) Change but not Remove", async () => {
    install(["hyperv.view", "hyperv.manage"]);
    renderWithProviders(<SwitchesSection device={HOST} />);
    await screen.findByText("Isolated");
    await userEvent.click(screen.getByRole("button", { name: "Actions for Isolated" }));
    expect(await screen.findByRole("menuitem", { name: "Change" })).toBeInTheDocument();
    expect(screen.queryByRole("menuitem", { name: "Remove" })).toBeNull();
  });
});

describe("a VM's Network card", () => {
  it("lists the adapters and adds one with a switch and a name, confirmed with the VM's name", async () => {
    const runs = install(MANAGER);
    renderWithProviders(<VmNetworkCard device={HOST} vm={detail()} />);
    expect(await screen.findByText("Network Adapter")).toBeInTheDocument();
    expect(screen.getByText(/00:15:5d:01:02:03/)).toBeInTheDocument();
    await userEvent.click(await screen.findByRole("button", { name: "Add network adapter" }));
    const dialog = await screen.findByRole("dialog");
    await waitFor(() => expect(within(dialog).getByRole("option", { name: /Isolated/ })).toBeInTheDocument());
    await userEvent.selectOptions(within(dialog).getByLabelText("Switch"), PRIVATE);
    await userEvent.type(within(dialog).getByLabelText("Adapter name"), "Backup");
    await userEvent.type(within(dialog).getByLabelText(/Type the name/), "hv-guest-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Add" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toEqual({ params: { vmId: G1, vmName: "hv-guest-1", switchId: PRIVATE, adapterName: "Backup" }, confirm: "hyperv.vm_nic_add:hv-guest-1" });
  });

  it("disables Add on a Generation 1 VM that runs, with the sentence", async () => {
    install(MANAGER);
    renderWithProviders(<VmNetworkCard device={HOST} vm={detail({ generation: 1, state: "running" })} />);
    const add = await screen.findByRole("button", { name: "Add network adapter" });
    expect(add).toBeDisabled();
    expect(add).toHaveAttribute("title", "Turn the VM off to change this");
    expect(screen.getByRole("button", { name: "Remove Network Adapter" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Change Network Adapter" })).toBeEnabled();
  });

  it("shows no buttons to someone who may only view", async () => {
    install(["hyperv.view"]);
    renderWithProviders(<VmNetworkCard device={HOST} vm={detail()} />);
    await screen.findByText("Network Adapter");
    expect(screen.queryByRole("button", { name: /Add network adapter/ })).toBeNull();
    expect(screen.queryByRole("button", { name: /Change Network Adapter/ })).toBeNull();
  });

  it("changes a VLAN while the VM runs, and sends only what was chosen", async () => {
    const runs = install(MANAGER);
    renderWithProviders(<VmNetworkCard device={HOST} vm={detail()} />);
    await userEvent.click(await screen.findByRole("button", { name: "Change Network Adapter" }));
    const dialog = await screen.findByRole("dialog");
    const save = within(dialog).getByRole("button", { name: "Save" });
    expect(save).toBeDisabled();
    await userEvent.selectOptions(within(dialog).getByLabelText("VLAN"), "access");
    expect(save).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText("VLAN number"), "4095");
    expect(within(dialog).getByText("A VLAN number is 1 to 4094.")).toBeInTheDocument();
    await userEvent.clear(within(dialog).getByLabelText("VLAN number"));
    await userEvent.type(within(dialog).getByLabelText("VLAN number"), "20");
    await userEvent.selectOptions(within(dialog).getByLabelText("DHCP guard"), "on");
    await userEvent.type(within(dialog).getByLabelText(/Type the name/), "hv-guest-1");
    await userEvent.click(save);
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toEqual({
      params: { vmId: G1, vmName: "hv-guest-1", adapterId: NIC, vlanMode: "access", vlanId: 20, dhcpGuard: true },
      confirm: "hyperv.vm_nic_set:hv-guest-1",
    });
  });

  describe("the switch of a clustered VM's adapter", () => {
    const peer = device("d2", "NODE2", { platform: "windows", hostname: "NODE2", agent: {} as Device["agent"] });
    const cluster = { state: "ok", localNode: "NODE1", name: "CL1", id: "c1", nodes: [{ name: "NODE1", state: "up" }, { name: "NODE2", state: "up" }], volumes: [], roles: [], cauRunning: false, truncated: false };
    const there = (...names: string[]) => ({ ...LIST, switches: names.map((n) => sw(n, n, "internal")) });

    async function choose(otherNode: HvSwitchList, extra: Partial<VmDetail["adapters"][number]> = {}) {
      const runs: FakeRequest[] = [];
      installFakeApi({
        ...baseRoutes(session(MANAGER)),
        "GET /devices": () => ok({ items: [HOST, peer], next: null }),
        "GET /devices/:id/changes": () => ok({ changes: [] }),
        "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
          ok({ action: req.params.action, takenAt: "2026-12-30T10:00:00Z", stale: false, data: req.params.action === "hyperv.cluster_status" ? cluster : req.params.id === "d2" ? otherNode : LIST, refreshing: false, offline: false }),
        "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
          runs.push(req);
          return ok({ runId: "r1" });
        },
        "GET /winmod/runs/:id": () => ok({ status: "succeeded", ok: true, data: { done: true }, finishedAt: "2026-12-30T10:00:00Z" }),
      } as Parameters<typeof installFakeApi>[0]);
      const vm = detail({ clustered: true });
      vm.adapters = [{ ...vm.adapters[0]!, ...extra }];
      renderWithProviders(<VmNetworkCard device={HOST} vm={vm} />);
      await userEvent.click(await screen.findByRole("button", { name: "Change Network Adapter" }));
      const dialog = await screen.findByRole("dialog");
      await userEvent.selectOptions(await within(dialog).findByLabelText("Switch"), await within(dialog).findByRole("option", { name: "Servers (internal)" }));
      await userEvent.type(within(dialog).getByLabelText(/Type the name/), "hv-guest-1");
      return { runs, dialog, save: within(dialog).getByRole("button", { name: "Save" }) };
    }

    it("is sent when every node has a switch of that name", async () => {
      const { runs, dialog, save } = await choose(there("Servers"));
      await waitFor(() => expect(save).toBeEnabled());
      expect(within(dialog).queryByText(/is not an external switch/)).not.toBeInTheDocument();
      await userEvent.click(save);
      await waitFor(() => expect(runs).toHaveLength(1));
      expect(runs[0]!.body).toEqual({ params: { vmId: G1, vmName: "hv-guest-1", adapterId: NIC, switchId: BUSY }, confirm: "hyperv.vm_nic_set:hv-guest-1" });
    });

    it("names the node that lacks it, and cannot be saved", async () => {
      const { dialog, save } = await choose(there("LAN"));
      expect(await within(dialog).findByText(/NODE2 has no switch named Servers/)).toBeInTheDocument();
      expect(save).toBeDisabled();
    });

    it("warns of protected network on a switch that is not external", async () => {
      const { dialog } = await choose(there("Servers"), { clusterMonitored: true });
      expect(within(dialog).getByText(/is not an external switch/)).toBeInTheDocument();
    });
  });

  it("offers the switch and protected network for a clustered VM's adapter, and sends what was chosen alone", async () => {
    const runs = install(MANAGER);
    renderWithProviders(<VmNetworkCard device={HOST} vm={detail({ clustered: true })} />);
    await userEvent.click(await screen.findByRole("button", { name: "Change Network Adapter" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).queryByLabelText("VLAN")).not.toBeInTheDocument();
    await userEvent.selectOptions(within(dialog).getByLabelText("Protected network"), "off");
    await userEvent.type(within(dialog).getByLabelText(/Type the name/), "hv-guest-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toEqual({
      params: { vmId: G1, vmName: "hv-guest-1", adapterId: NIC, clusterMonitored: false },
      confirm: "hyperv.vm_nic_set:hv-guest-1",
    });
  });

  it("does not offer a MAC address change while the VM runs, and offers it when it is off", async () => {
    install(MANAGER);
    const running = renderWithProviders(<VmNetworkCard device={HOST} vm={detail()} />);
    await userEvent.click(await screen.findByRole("button", { name: "Change Network Adapter" }));
    let dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByRole("option", { name: "Static" })).toBeDisabled();
    expect(within(dialog).getByText(/Turn the VM off to change this/)).toBeInTheDocument();
    running.unmount();
    const runs = install(MANAGER);
    renderWithProviders(<VmNetworkCard device={HOST} vm={detail({ state: "off" })} />);
    await userEvent.click(await screen.findByRole("button", { name: "Change Network Adapter" }));
    dialog = await screen.findByRole("dialog");
    await userEvent.selectOptions(within(dialog).getByLabelText("MAC address"), "static");
    await userEvent.type(within(dialog).getByLabelText("Address"), "00:15:5D:AA:BB:01");
    await userEvent.type(within(dialog).getByLabelText(/Type the name/), "hv-guest-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toEqual({
      params: { vmId: G1, vmName: "hv-guest-1", adapterId: NIC, macMode: "static", mac: "00:15:5D:AA:BB:01" },
      confirm: "hyperv.vm_nic_set:hv-guest-1",
    });
  });

  it("disconnects an adapter", async () => {
    const runs = install(MANAGER);
    renderWithProviders(<VmNetworkCard device={HOST} vm={detail()} />);
    await userEvent.click(await screen.findByRole("button", { name: "Change Network Adapter" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.selectOptions(within(dialog).getByLabelText("Connection"), "none");
    await userEvent.type(within(dialog).getByLabelText(/Type the name/), "hv-guest-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toMatchObject({ params: { adapterId: NIC, disconnect: true } });
  });

  it("removes an adapter after the VM's name is typed", async () => {
    const runs = install(MANAGER);
    renderWithProviders(<VmNetworkCard device={HOST} vm={detail()} />);
    await userEvent.click(await screen.findByRole("button", { name: "Remove Network Adapter" }));
    const dialog = await screen.findByRole("dialog");
    const remove = within(dialog).getByRole("button", { name: "Remove" });
    expect(remove).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox"), "hv-guest-1");
    await userEvent.click(remove);
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(runs[0]!.body).toEqual({ params: { vmId: G1, vmName: "hv-guest-1", adapterId: NIC }, confirm: "hyperv.vm_nic_remove:hv-guest-1" });
  });
});
