import { describe, expect, it } from "vitest";
import { cleanup, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceRole, DeviceRoles } from "../../../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../test/fakeApi";
import { device, history, inventory, metrics } from "../../../../test/fixtures";
import { renderApp } from "../../../../test/render";
import { DEVICE_MODULE_TABS, moduleTabState } from "../moduleTabs";
import { HYPERV_REFUSALS, refusalText } from "./refusals";
import type { HvInventory, HvJob, HvStatus, VmDetail, VmPage, VmRow } from "./types";
import { bulkActions, hasBulkActions, vmActions, type VmAction } from "./vmRegistry";
import { enumText, stateTone } from "./core/vmText";

// The Hyper-V tab (ADR-0099): who sees it, the overview, the VM list and detail, Tasks and the states between.

const AGENT = {
  version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-05T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null,
};
const HOST = device("d1", "EASYRMM-HV", { platform: "windows", osDescription: "Windows Server 2025", agent: AGENT });
const role = (enabled = true): DeviceRole => ({ name: "hyperv", state: "present", module: "hyperv", label: "Hyper-V", enabled });
const roles = (r: DeviceRole[], known = true): DeviceRoles => ({ known, reportedAt: "2026-12-05T10:00:00Z", roles: r });

const STATUS: HvStatus = {
  serviceState: "running", tools: "present", toolsFeature: "installed", supported: true, osBuild: 26100, hypervisorPresent: true, serverCore: false,
  cluster: { node: false, name: "" },
  host: {
    logicalProcessors: 4, memoryBytes: 12883906560, memoryFreeBytes: 9502371840, vmPath: "C:\\ProgramData\\Microsoft\\Windows\\Hyper-V",
    vhdPath: "C:\\HyperV", numaSpanning: true, enhancedSession: false, defaultVersion: "12.0",
    migration: { enabled: false, authentication: "cred_ssp", performance: "compression", maxMigrations: 2, maxStorageMigrations: 2, networks: [] },
  },
  replicaServer: { enabled: false, allowAnyServer: false, kerberosPort: 80, certificatePort: 443 },
  counts: { total: 2, off: 1, running: 1 },
  volumes: [{ path: "C:\\", freeBytes: 137e9, sizeBytes: 160e9 }],
};
const row = (id: string, name: string, extra: Partial<VmRow> = {}): VmRow => ({
  id, name, state: "off", generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false,
  biosSerial: "1234", macs: [], ...extra,
});
const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const G2 = "b1ff204a-031a-4097-8b66-7d5b4533771d";
const PAGE1: VmPage = { items: [row(G1, "hv-guest-1", { state: "running", cpuUsage: 7, memoryAssigned: 1 << 30, uptimeSeconds: 3700 })], next: `${G1}|hv-guest-1`, total: 2 };
const PAGE2: VmPage = { items: [row(G2, "hv-guest-2")], next: null, total: 2 };
const DETAIL: VmDetail = {
  ...PAGE1.items[0]!,
  notes: "", path: "C:\\HyperV\\hv-guest-1", checkpointPath: "", smartPagingPath: "", autoStartAction: "start_if_running", autoStartDelay: 0,
  autoStopAction: "save", checkpointType: "production",
  processor: { count: 2, reserve: 0, maximum: 100, weight: 100, compatibility: false, exposeVirtualization: false },
  memory: { dynamic: false, startup: 1 << 30, minimum: 1 << 29, maximum: 1 << 40, buffer: 20, priority: 50 },
  firmware: { secureBoot: true, template: "MicrosoftWindows", bootOrder: ["network", "drive"] },
  security: { tpm: false, shielded: false },
  disks: [{ controller: "scsi", number: 0, location: 0, path: "C:\\HyperV\\hv-guest-1\\a.avhdx", vhd: { format: "vhdx", type: "differencing", sizeBytes: 10 << 30, fileSizeBytes: 4 << 20, minimumSizeBytes: null, parentPath: "C:\\HyperV\\hv-guest-1\\a.vhdx" } }],
  dvds: [],
  adapters: [{ id: "45a9708c", name: "Network Adapter", switchId: "d877", switchName: "Internal", connected: true, mac: "", dynamicMac: true, vlanMode: "untagged", vlanId: 0, ips: [] }],
  integrationServices: [{ id: "84ea", name: "Heartbeat", enabled: true, status: "ok" }],
  metering: false, replication: { state: "disabled", mode: "none", health: "not_applicable" }, checkpointCount: 1, parentCheckpointId: "", shielded: false, job: null,
};
const JOBS: { items: HvJob[] } = {
  items: [{ id: "j1", type: "Creating Virtual Machine Snapshot", typeCode: 5, vmId: G1, vmName: "hv-guest-1", percent: 40, state: "running", started: "2026-12-05T09:00:00Z", errorCode: 0, message: "" }],
};

const TECH = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view", "hyperv.operate"] });
const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view", "hyperv.operate", "hyperv.manage"] });

interface Setup {
  status?: HvStatus;
  offline?: boolean;
  inventory?: HvInventory;
  list?: (after: string | undefined) => VmPage;
  jobs?: { items: HvJob[] };
}

function routes(session: ReturnType<typeof sessionView>, s: Setup = {}) {
  const dataFor = (action: string, body: { params?: Record<string, unknown> }): unknown => {
    switch (action) {
      case "hyperv.status": return s.status ?? STATUS;
      case "hyperv.host_trust_status": return { domainMember: true, domainController: false, domain: "contoso.test", computerName: "EASYRMM-HV", computerSid: "S-1-5-21-1-2-3-1001", members: [], grants: [], ended: [], smbInbound: false, listenerRule: true, smbEncryption: false };
      case "hyperv.inventory": return s.inventory ?? { total: 2, truncated: false, vms: [] };
      case "hyperv.vm_list": return (s.list ?? ((after) => (after ? PAGE2 : PAGE1)))(body.params?.after as string | undefined);
      case "hyperv.vm_get": return DETAIL;
      case "hyperv.tasks": return s.jobs ?? { items: [] };
      default: return null;
    }
  };
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(HOST),
    "GET /devices/:id/roles": ok(roles([role()])),
    "GET /devices/:id/hyperv/operations": ok({ items: [] }),
    "GET /hyperv/hosts/:id/sessions": ok({ items: [] }),
    "GET /hyperv/hosts/:id/guests": ok({ items: [] }),
    "GET /devices/:id/hyperv/guest-link": ok({ linked: null, proposed: [] }),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "GET /devices/:id/defender": { status: 404, body: { error: { code: "not_found", message: "none" } } },
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
      ok({ action: req.params.action, takenAt: "2026-12-05T10:00:00Z", stale: false, data: dataFor(req.params.action!, req.body as { params?: Record<string, unknown> }), refreshing: false, offline: s.offline ?? false }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) =>
      ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-12-05T11:00:00Z" }),
    "GET /winmod/runs/:id": (req: FakeRequest) => {
      const action = req.params.id!;
      return ok({ runId: action, deviceId: "d1", action, version: 1, status: "succeeded", finishedAt: "2026-12-05T10:00:00Z", ok: true, data: action === "hyperv.host_browse" ? BROWSE : { installed: true, restartNeeded: false } });
    },
  } as Parameters<typeof installFakeApi>[0];
}

const BROWSE = {
  path: "", parent: "", volumes: [{ path: "C:\\", label: "Windows", freeBytes: 1e11, sizeBytes: 1.6e11 }],
  defaults: [{ label: "Virtual machines", path: "C:\\ProgramData\\Microsoft\\Windows\\Hyper-V" }], items: [], truncated: false,
};

const tab = DEVICE_MODULE_TABS.find((t) => t.id === "hyperv")!;

describe("the Hyper-V tab rule", () => {
  const can = (p: string) => p === "hyperv.view";
  it("is shown only with the role found, the module on and the permission", () => {
    expect(moduleTabState(tab, roles([role()]), can)).toBe("shown");
    expect(moduleTabState(tab, roles([role(false)]), can)).toBe("off");
    expect(moduleTabState(tab, roles([]), can)).toBe("absent");
    expect(moduleTabState(tab, roles([role()], false), can)).toBe("absent");
    expect(moduleTabState(tab, roles([role()]), () => false)).toBe("absent");
  });
});

describe("text and registries", () => {
  it("names enums and colours states", () => {
    expect(enumText("running_critical")).toBe("Running, critical");
    expect(enumText("")).toBe("—");
    expect(stateTone("running")).toBe("ok");
    expect(stateTone("off_critical")).toBe("danger");
    expect(stateTone("saved")).toBe("warn");
  });
  it("offers each action only to who holds its permission and for the VMs it fits", () => {
    const start: VmAction = { key: "start", label: "Start", permission: "hyperv.operate", tier: 1, order: 2, bulk: true, when: (v) => v.state === "off", dialog: () => null };
    const del: VmAction = { key: "delete", label: "Delete", permission: "hyperv.destroy", tier: 3, order: 1, tone: "danger", dialog: () => null };
    const off = row("a", "a");
    expect(vmActions(off, () => true, [start, del]).map((a) => a.key)).toEqual(["delete", "start"]);
    expect(vmActions(off, (p) => p === "hyperv.operate", [start, del]).map((a) => a.key)).toEqual(["start"]);
    expect(vmActions(row("b", "b", { state: "running" }), () => true, [start, del]).map((a) => a.key)).toEqual(["delete"]);
    expect(bulkActions([off, row("c", "c")], () => true, [start, del]).map((a) => a.key)).toEqual(["start"]);
    expect(bulkActions([off, row("b", "b", { state: "running" })], () => true, [start, del])).toEqual([]);
    expect(bulkActions([], () => true, [start])).toEqual([]);
    expect(hasBulkActions(() => true, [start])).toBe(true);
    expect(hasBulkActions(() => false, [start])).toBe(false);
  });
  it("says a refusal in plain words, and falls back to the script's own", () => {
    expect(refusalText({ code: "vm_renamed", message: "x" })).toBe(HYPERV_REFUSALS.vm_renamed);
    expect(refusalText({ code: "something_new", message: "The script says so." })).toBe("The script says so.");
  });
});

describe("the Hyper-V tab", () => {
  async function open(session = ADMIN, setup: Setup = {}, path = "/devices/d1?tab=hyperv") {
    const api = installFakeApi(routes(session, setup));
    renderApp(path);
    await screen.findByRole("tab", { name: "Hyper-V" });
    return api;
  }

  it("shows the host: tiles, volumes and facts", async () => {
    await open();
    expect(await screen.findByText("Virtual machine folder")).toBeInTheDocument();
    expect(screen.getAllByText("Virtual machines").length).toBeGreaterThan(1);
    expect(screen.getByText(/free of/)).toBeInTheDocument();
    expect(screen.getByRole("radio", { name: "Overview" })).toBeChecked();
  });

  it("says the number of virtual machines is unknown, not zero, while the service is stopped", async () => {
    await open(ADMIN, { status: { ...STATUS, serviceState: "stopped", host: null, replicaServer: null, counts: null, volumes: [] } });
    expect(await screen.findByText("Unknown")).toBeInTheDocument();
    expect(screen.getByText("Hyper-V service: stopped")).toBeInTheDocument();
  });

  it("offers the tools install when they are missing, and confirms with the computer's name", async () => {
    const api = await open(ADMIN, { status: { ...STATUS, tools: "missing", host: null, replicaServer: null, counts: null, volumes: [] } });
    await userEvent.click(await screen.findByRole("button", { name: "Install Hyper-V PowerShell tools" }));
    const dialog = await screen.findByRole("dialog");
    const confirm = within(dialog).getByRole("button", { name: "Install" });
    expect(confirm).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox"), "EASYRMM-HV");
    await userEvent.click(confirm);
    await waitFor(() => expect(api.callsTo("POST /devices/:id/winmod/:action")).toHaveLength(1));
    const call = api.call("POST /devices/:id/winmod/:action");
    expect(call.params.action).toBe("hyperv.tools_install");
    expect(call.body).toEqual({ params: { device: "EASYRMM-HV" }, confirm: "hyperv.tools_install:EASYRMM-HV" });
  });

  it("turns the host's enhanced session mode on only after the computer's name is typed, and sends the setting it asked for", async () => {
    const api = await open();
    expect(await screen.findByText("Enhanced session")).toBeInTheDocument();
    await userEvent.click(await screen.findByRole("button", { name: "Turn on" }));
    const dialog = await screen.findByRole("dialog");
    const confirm = within(dialog).getByRole("button", { name: "Turn on" });
    expect(confirm).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox"), "EASYRMM-HV");
    await userEvent.click(confirm);
    await waitFor(() => expect(api.callsTo("POST /devices/:id/winmod/:action")).toHaveLength(1));
    const call = api.call("POST /devices/:id/winmod/:action");
    expect(call.params.action).toBe("hyperv.host_enhanced_session");
    expect(call.body).toEqual({ params: { device: "EASYRMM-HV", enabled: true }, confirm: "hyperv.host_enhanced_session:EASYRMM-HV" });
  });

  it("offers turning the enhanced session off when it is on, and not to someone without hyperv.manage", async () => {
    await open(ADMIN, { status: { ...STATUS, host: { ...STATUS.host!, enhancedSession: true } } });
    expect(await screen.findByRole("button", { name: "Turn off" })).toBeInTheDocument();
    cleanup();
    await open(TECH);
    await screen.findByText("Virtual machine folder");
    expect(screen.queryByRole("button", { name: /^Turn (on|off)$/ })).toBeNull();
  });

  it("does not offer the install to someone without hyperv.manage", async () => {
    await open(TECH, { status: { ...STATUS, tools: "missing", host: null, replicaServer: null, counts: null, volumes: [] } });
    expect(await screen.findByText(/tools are missing/i)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Install Hyper-V PowerShell tools" })).toBeNull();
  });

  it("disables the install while the computer is offline, and says so", async () => {
    await open(ADMIN, { offline: true, status: { ...STATUS, tools: "missing", host: null, replicaServer: null, counts: null, volumes: [] } });
    const button = await screen.findByRole("button", { name: "Install Hyper-V PowerShell tools" });
    expect(button).toBeDisabled();
    expect(button).toHaveAttribute("title", "This computer is offline.");
    expect(screen.getByText(/not checking in/)).toBeInTheDocument();
  });

  it("explains an unsupported computer, a stopped service and a missing hypervisor, and holds the other sections back", async () => {
    await open(ADMIN, { status: { ...STATUS, supported: false, osBuild: 9600 } });
    expect(await screen.findByText("This computer cannot be managed")).toBeInTheDocument();
    await userEvent.click(screen.getByRole("radio", { name: "Virtual machines" }));
    expect(await screen.findByText(/cannot be managed: Hyper-V management needs/)).toBeInTheDocument();
  });

  it("warns about a service that does not run, a hypervisor that is off and a cluster node", async () => {
    await open(ADMIN, { status: { ...STATUS, serviceState: "stopped", hypervisorPresent: false, cluster: { node: true, name: "CL1" } } });
    expect(await screen.findByText("The Hyper-V service is not running")).toBeInTheDocument();
    expect(screen.getByText("The hypervisor is not running")).toBeInTheDocument();
    expect(screen.getByText("Cluster node: CL1")).toBeInTheDocument();
  });

  it("says when the inventory was cut", async () => {
    await open(ADMIN, { inventory: { total: 900, truncated: true, vms: [] } });
    expect(await screen.findByText(/This host has 900 virtual machines/)).toBeInTheDocument();
  });

  it("lists the VMs, pages with Load more and shows the empty state", async () => {
    await open(ADMIN, {}, "/devices/d1?tab=hyperv&section=machines");
    expect(await screen.findByText("hv-guest-1")).toBeInTheDocument();
    expect(screen.getByText("7%")).toBeInTheDocument();
    expect(screen.queryByText("hv-guest-2")).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Load more" }));
    expect(await screen.findByText("hv-guest-2")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Load more" })).toBeNull();
  });

  it("shows the empty state of a host with no VM", async () => {
    await open(ADMIN, { list: () => ({ items: [], next: null, total: 0 }) }, "/devices/d1?tab=hyperv&section=machines");
    expect(await screen.findByText("No virtual machines on this host yet")).toBeInTheDocument();
  });

  it("asks again with the search only after it has held still", async () => {
    const api = await open(ADMIN, {}, "/devices/d1?tab=hyperv&section=machines");
    await screen.findByText("hv-guest-1");
    const before = api.callsTo("POST /devices/:id/winmod-read/:action").filter((c) => c.params.action === "hyperv.vm_list").length;
    await userEvent.type(screen.getByRole("textbox", { name: "Search" }), "hv-g");
    const asked = () => api.callsTo("POST /devices/:id/winmod-read/:action").filter((c) => c.params.action === "hyperv.vm_list").map((c) => (c.body as { params: { match?: string } }).params.match);
    expect(asked().length).toBe(before);
    await waitFor(() => expect(asked()).toContain("hv-g"), { timeout: 2500 });
    expect(asked().filter((m) => m !== undefined && m !== "hv-g")).toEqual([]);
  });

  it("opens the same menu from a right-click and from the row's button", async () => {
    await open(ADMIN, {}, "/devices/d1?tab=hyperv&section=machines");
    const r = (await screen.findByText("hv-guest-1")).closest("tr")!;
    await userEvent.pointer({ keys: "[MouseRight]", target: r });
    const viaContext = (await screen.findAllByRole("menuitem")).map((i) => i.textContent);
    await userEvent.keyboard("{Escape}");
    await waitFor(() => expect(screen.queryByRole("menu")).toBeNull());
    await userEvent.click(within(r).getByRole("button", { name: "Actions for hv-guest-1" }));
    const viaButton = (await screen.findAllByRole("menuitem")).map((i) => i.textContent);
    expect(viaButton).toEqual(viaContext);
    expect(viaButton).toContain("Open details");
  });

  it("opens a VM from a deep link and goes back", async () => {
    await open(ADMIN, {}, `/devices/d1?tab=hyperv&section=machines&vm=${G1}`);
    expect(await screen.findByRole("heading", { name: "hv-guest-1" })).toBeInTheDocument();
    expect(await screen.findByText("Integration services")).toBeInTheDocument();
    expect(screen.getByText(/Generation/)).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Virtual machines" }));
    expect(await screen.findByRole("button", { name: "Load more" })).toBeInTheDocument();
    expect(screen.getByTestId("location").textContent).not.toContain("vm=");
  });

  it("shows the tasks, and its empty state", async () => {
    await open(ADMIN, { jobs: JOBS }, "/devices/d1?tab=hyperv&section=tasks");
    expect(await screen.findByText("Creating Virtual Machine Snapshot")).toBeInTheDocument();
    expect(screen.getByText("40%")).toBeInTheDocument();
  });

  it("shows no tasks when none ran", async () => {
    await open(ADMIN, {}, "/devices/d1?tab=hyperv&section=tasks");
    expect(await screen.findByText("No tasks")).toBeInTheDocument();
  });
});

describe("the guest link on the pages", () => {
  const link = (over: Record<string, unknown> = {}) => ({
    hostId: "h9", hostName: "HV-9", organizationId: "o1", siteId: "s1", vmId: G1, vmName: "web-01", state: "running", linkState: "none", guest: null,
    candidates: [], decidedAt: null, seenAt: "2026-12-07T06:00:00Z", ...over,
  });

  it("shows the virtual machine a computer is on its Overview, linked to the host's page", async () => {
    installFakeApi({ ...routes(ADMIN), "GET /devices/:id/hyperv/guest-link": ok({ linked: link({ linkState: "linked", guest: { id: "d1", name: "EASYRMM-HV" } }), proposed: [] }) } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices/d1");
    const host = await screen.findByRole("link", { name: "HV-9" });
    expect(host).toHaveAttribute("href", `/devices/h9?tab=hyperv&section=machines&vm=${G1}`);
    expect(screen.getByText(/Virtual machine “web-01” on/)).toBeInTheDocument();
  });

  it("shows a proposal on the Overview with a Review button for who may manage, and not for who may not", async () => {
    const proposal = { linked: null, proposed: [link({ linkState: "proposed", candidates: [{ id: "d1", name: "EASYRMM-HV", evidence: ["serial"] }] })] };
    installFakeApi({ ...routes(ADMIN), "GET /devices/:id/hyperv/guest-link": ok(proposal) } as Parameters<typeof installFakeApi>[0]);
    const { unmount } = renderApp("/devices/d1");
    expect(await screen.findByText(/Perhaps the virtual machine/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Review" })).toBeInTheDocument();
    unmount();
    installFakeApi({ ...routes(TECH), "GET /devices/:id/hyperv/guest-link": ok(proposal) } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices/d1");
    expect(await screen.findByText(/Perhaps the virtual machine/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Review" })).toBeNull();
  });

  it("shows the link in the host's list", async () => {
    installFakeApi({
      ...routes(ADMIN),
      "GET /hyperv/hosts/:id/guests": ok({ items: [link({ hostId: "d1", vmId: G1, linkState: "linked", guest: { id: "d7", name: "WEB-01" } })] }),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices/d1?tab=hyperv&section=machines");
    expect(await screen.findByText("WEB-01")).toBeInTheDocument();
  });
});
