import { beforeEach, describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device, org } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { HYPERV_REFUSALS } from "../refusals";
import type { VmDetail, VmRow } from "../types";
import { VM_ACTIONS, VM_VIEWS, vmActions } from "../vmRegistry";
import { HYPERV_SECTIONS } from "../sections";
import { BUTTONS, BUTTON_ORDER, ReplicationView, healthTone } from "./ReplicationView";
import { ReplicaSection } from "./ReplicaSection";
import { peerFor, shortName } from "./useReplica";
import { PlannedDialog } from "./ReplicaDialogs";
import type { ReplicaHostStatus, ReplicaStatus, ReplicaVmStatus } from "./types";

const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const row = (extra: Partial<VmRow> = {}): VmRow => ({
  id: G1, name: "web-1", state: "running", generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false, biosSerial: "", macs: [], ...extra,
});
const detail = { id: G1, name: "web-1", clustered: false } as unknown as VmDetail;
const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });
const PEER = device("d2", "EASYRMM-HV2", { platform: "windows" });
const SESSION = sessionView({ isSuperAdmin: false, permissions: ["hyperv.view", "hyperv.manage", "hyperv.destroy"] });
const ADMIN = (_p: string) => true;
const TECH = (p: string) => p === "hyperv.view" || p === "hyperv.operate";

const vmStatus = (extra: Partial<ReplicaVmStatus> = {}): ReplicaVmStatus => ({
  vmId: G1, name: "web-1", state: "replicating", mode: "primary", health: "normal", relationship: "simple", primaryServer: "easyrmm-hv.corp.example", replicaServer: "easyrmm-hv2.corp.example",
  replicaPort: 80, authentication: "kerberos", frequencySeconds: 300, compression: true, lastReplication: "2026-12-17T10:00:00Z", pendingBytes: 0, missedCycles: 0,
  allowed: ["failover_prepare", "remove"], protection: { protected: true, reasons: ["registered", "vtpm"] }, unencrypted: true, risks: [], ...extra,
});

/** What the fake host refuses as not set up by EasyRMM; nothing unless a test sets it. */
const server: { refuse?: (params: Record<string, unknown>) => boolean } = {};
beforeEach(() => {
  server.refuse = undefined;
});

function install(status: ReplicaStatus, allowUnencrypted = true) {
  const runs: Record<string, FakeRequest> = {};
  let refused = false;
  installFakeApi({
    ...baseRoutes(SESSION),
    "GET /devices": ok({ items: [HOST, PEER] }),
    "GET /organizations": ok({ items: [org(HOST.organizationId, "Northwind Traders", { hypervAllowUnencryptedReplica: allowUnencrypted })] }),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) => ok({ action: req.params.action, takenAt: "2026-12-17T10:00:00Z", stale: false, data: status, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs[req.params.action!] = req;
      refused = server.refuse?.((req.body as { params: Record<string, unknown> }).params) === true;
      return ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-12-17T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) =>
      ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-12-17T10:00:00Z", ok: !refused,
        failure: refused ? { code: "replica_not_ours", message: "not ours" } : undefined,
        data: refused ? undefined : { opId: "o", jobId: null, state: "running", revision: 1, epoch: 1, alreadyStarted: false } }),
  } as Parameters<typeof installFakeApi>[0]);
  return runs;
}
const vmReply = (extra: Partial<ReplicaVmStatus> = {}): ReplicaStatus => ({ scope: "vm", host: null, vm: vmStatus(extra) });

/**
 * A switch-over's world: this host (d1) is a replica with the switch allowed, and the peer (d2, the old primary) answers a host-wide read with
 * the one VM in the state the argument gives. The confirm-time forced read of the peer reads d2; the view's own read reads d1.
 */
function installSwitch(peerVm: { mode: string; state: string; power: string }) {
  const runs: Record<string, FakeRequest> = {};
  const hostVm = vmReply({ mode: "replica", state: "failed_over", allowed: ["failover_switch", "remove"], primaryServer: "easyrmm-hv2.corp.example" });
  const peerHost: ReplicaStatus = {
    scope: "host", vm: null,
    host: {
      enabled: true, authentication: "kerberos", kerberosPort: 80, allowAnyServer: false, firewall: { present: true, enabled: true }, authorizations: [],
      vms: [{ id: G1, name: "web-1", state: peerVm.state, mode: peerVm.mode, health: "normal", power: peerVm.power }], fqdn: "easyrmm-hv2.corp.example", truncated: false,
    },
  };
  installFakeApi({
    ...baseRoutes(SESSION),
    "GET /devices": ok({ items: [HOST, PEER] }),
    "GET /organizations": ok({ items: [org(HOST.organizationId, "Northwind Traders", { hypervAllowUnencryptedReplica: true })] }),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
      ok({ action: req.params.action, takenAt: "2026-12-17T10:00:00Z", stale: false, data: req.params.id === "d2" ? peerHost : hostVm, refreshing: false, offline: false }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs[req.params.action!] = req;
      return ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-12-17T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) =>
      ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-12-17T10:00:00Z", ok: true,
        data: { opId: "o", jobId: null, state: "running", revision: 1, epoch: 1, alreadyStarted: false } }),
  } as Parameters<typeof installFakeApi>[0]);
  return runs;
}

describe("what the package adds to the tab", () => {
  it("offers Replicate only to who may manage, for a VM with no replication that is not clustered or half made, as a tier 3 action", () => {
    const keys = (vm: VmRow, can: (p: string) => boolean) => vmActions(vm, can as never, VM_ACTIONS).map((a) => a.key);
    expect(keys(row(), ADMIN)).toContain("replicate");
    expect(keys(row(), TECH)).not.toContain("replicate");
    expect(keys(row({ replicationHealth: "normal" }), ADMIN)).not.toContain("replicate");
    expect(keys(row({ clustered: true }), ADMIN)).not.toContain("replicate");
    expect(keys(row({ incomplete: true }), ADMIN)).not.toContain("replicate");
    expect(VM_ACTIONS.find((a) => a.key === "replicate")!.tier).toBe(3);
  });
  it("adds the Replication view and section for who may view", () => {
    expect(VM_VIEWS.find((v) => v.id === "replication")).toMatchObject({ label: "Replication", permission: "hyperv.view" });
    expect(HYPERV_SECTIONS.find((s) => s.id === "replication")).toMatchObject({ label: "Replication", permission: "hyperv.view" });
  });
  it("has a button for each table action, in the permission of the server's table, and a sentence for each refusal the scripts print", () => {
    expect(Object.keys(BUTTONS).sort()).toEqual([...BUTTON_ORDER].sort());
    expect(BUTTONS.enable.permission).toBe("hyperv.manage");
    expect(BUTTONS.failover_test_start.permission).toBe("hyperv.manage");
    for (const a of ["failover_prepare", "failover_cancel", "failover_switch", "reverse", "remove"] as const) expect(BUTTONS[a].permission).toBe("hyperv.destroy");
    for (const a of ["suspend", "resume", "resync"] as const) expect(BUTTONS[a].permission).toBe("hyperv.manage");
    for (const c of ["replica_state", "replica_critical", "replica_firewall_missing", "replica_port_differs", "replica_same_host", "replica_no_test"]) expect(HYPERV_REFUSALS[c]).toBeTruthy();
  });
  it("matches a server's name with a computer by its first label", () => {
    expect(shortName("HV2.corp.example")).toBe("hv2");
    expect(peerFor("easyrmm-hv2.corp.example", [HOST, PEER])?.id).toBe("d2");
    expect(peerFor("other.corp.example", [HOST, PEER])).toBeUndefined();
    expect(peerFor("", [HOST, PEER])).toBeUndefined();
    expect(healthTone("normal")).toBe("ok");
    expect(healthTone("critical")).toBe("danger");
  });
});

describe("the Replication view", () => {
  it("shows the health and what it replicates to, the warning that it is not encrypted, the protection, and only the buttons the computer says may start", async () => {
    install(vmReply());
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    expect(await screen.findByText("Health normal")).toBeInTheDocument();
    expect(screen.getByText(/not encrypted on the network/)).toBeInTheDocument();
    expect(screen.getByText(/virtual TPM are protected/)).toBeInTheDocument();
    expect(screen.getByText("easyrmm-hv2.corp.example:80")).toBeInTheDocument();
    const group = screen.getByRole("group", { name: "Replication actions" });
    expect(within(group).getAllByRole("button").map((b) => b.textContent)).toEqual(["Planned failover, part 1...", "Remove the replication..."]);
  });
  it("warns, without blocking, that a virtual TPM or Secure Boot may keep the copy from starting on the other host", async () => {
    install(vmReply({ risks: ["vtpm", "secure_boot"] }));
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    expect(await screen.findByText("This copy may not start on the other host")).toBeInTheDocument();
    expect(screen.getByText(/key protector belongs to this host/)).toBeInTheDocument();
    expect(screen.getByText(/uses Secure Boot/)).toBeInTheDocument();
    expect(within(screen.getByRole("group", { name: "Replication actions" })).getAllByRole("button").length).toBeGreaterThan(0);
  });
  it("offers the second part of a planned failover on a replica, and the reversal after a failover", async () => {
    install(vmReply({ mode: "replica", allowed: ["failover_switch", "failover_test_start", "failover_test_stop", "remove"], unencrypted: true }));
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    const group = await screen.findByRole("group", { name: "Replication actions" });
    expect(within(group).getAllByRole("button").map((b) => b.textContent)).toEqual(["Test the replica...", "End the test...", "Planned failover, part 2...", "Remove the replication..."]);
  });
  it("offers turning replication on for a VM that has none, and says nothing about encryption", async () => {
    install(vmReply({ mode: "none", state: "disabled", health: "not_applicable", allowed: ["enable"], unencrypted: false, protection: { protected: true, reasons: ["registered"] } }));
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    expect(await screen.findByText("Not replicated")).toBeInTheDocument();
    expect(screen.queryByText(/not encrypted on the network/)).toBeNull();
    expect(within(screen.getByRole("group", { name: "Replication actions" })).getAllByRole("button")).toHaveLength(1);
  });
  it("sends the removal with the typed name and a fresh operation-free request, and shows the refusal in the dialog", async () => {
    const runs = install(vmReply());
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    await userEvent.click(await screen.findByRole("button", { name: "Remove the replication..." }));
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Remove the replication" });
    expect(go).toBeDisabled();
    expect(within(dialog).getByText(/never deletes it|EasyRMM never deletes it/)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByRole("textbox"), "web-1");
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.replica_remove"]).toBeDefined());
    const body = runs["hyperv.replica_remove"]!.body as { params: Record<string, unknown>; confirm?: string };
    expect(body.confirm).toBe("hyperv.replica_remove:web-1");
    // Removing is not an operation: the server refuses an operation ID on it.
    expect(body.params).toEqual({ vmId: G1, vmName: "web-1" });
  });
  it("resumes at once, with no confirmation, from a primary in error", async () => {
    const runs = install(vmReply({ state: "error", health: "critical", allowed: ["remove", "resume"] }));
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    await userEvent.click(await screen.findByRole("button", { name: "Resume" }));
    await waitFor(() => expect(runs["hyperv.replica_resume"]).toBeDefined());
    expect(runs["hyperv.replica_resume"]!.body).toEqual({ params: { vmId: G1, vmName: "web-1" } });
    expect(screen.queryByRole("dialog")).toBeNull();
  });
  it.each([
    ["suspend", "Suspend...", "Suspend", ["failover_prepare", "remove", "suspend"]],
    ["resync", "Resynchronize...", "Resynchronize", ["remove", "resync"]],
  ] as const)("asks for the typed name before %s, and sends only the VM", async (action, open, go, allowed) => {
    const runs = install(vmReply({ allowed: [...allowed] }));
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    await userEvent.click(await screen.findByRole("button", { name: open }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "web-1");
    await userEvent.click(within(dialog).getByRole("button", { name: go }));
    await waitFor(() => expect(runs[`hyperv.replica_${action}`]).toBeDefined());
    expect(runs[`hyperv.replica_${action}`]!.body).toEqual({ params: { vmId: G1, vmName: "web-1" }, confirm: `hyperv.replica_${action}:web-1` });
  });
  it("lists a replica's recovery points, and only a replica's", async () => {
    const points = { vmId: G1, mode: "replica", state: "replicating", truncated: false, points: [{ id: "p1", name: "web-1 - point", type: "app_consistent_replica", createdAt: "2026-12-17T09:00:00Z" }] };
    installFakeApi({
      ...baseRoutes(SESSION),
      "GET /devices": ok({ items: [HOST, PEER] }),
      "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
        ok({ action: req.params.action, takenAt: "2026-12-17T10:00:00Z", stale: false, refreshing: false, offline: false,
          data: req.params.action === "hyperv.replica_recovery_points" ? points : vmReply({ mode: "replica", allowed: ["remove"] }) }),
    } as Parameters<typeof installFakeApi>[0]);
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    expect(await screen.findByText("Application consistent")).toBeInTheDocument();
    expect(screen.getByText("Recovery points")).toBeInTheDocument();
  });
  it("turns on replication with the other host, its name, the interval and a fresh operation ID, after the typed name", async () => {
    const runs = install(vmReply({ mode: "none", state: "disabled", health: "not_applicable", allowed: ["enable"], unencrypted: false }));
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    await userEvent.click(await screen.findByRole("button", { name: "Turn on replication..." }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/is not encrypted on the network/)).toBeInTheDocument();
    const go = within(dialog).getByRole("button", { name: "Turn on replication" });
    await userEvent.selectOptions(within(dialog).getByRole("combobox", { name: /Replicate to/ }), "d2");
    expect(within(dialog).getByRole("textbox", { name: /Its name for Kerberos/ })).toHaveValue("EASYRMM-HV2");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Type web-1 to confirm" }), "web-1");
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.replica_enable"]).toBeDefined());
    const body = runs["hyperv.replica_enable"]!.body as { params: Record<string, unknown>; confirm?: string };
    expect(body.confirm).toBe("hyperv.replica_enable:web-1");
    expect(body.params).toMatchObject({ vmId: G1, peerDeviceId: "d2", replicaServer: "EASYRMM-HV2", frequencySeconds: "300", recoveryPoints: 0 });
    expect(String(body.params.opId)).toMatch(/^[0-9a-f-]{36}$/);
  });
  it("switches over only after a fresh read shows the old primary a prepared, powered-off primary", async () => {
    const runs = installSwitch({ mode: "primary", state: "prepared_for_failover", power: "off" });
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    await userEvent.click(await screen.findByRole("button", { name: "Planned failover, part 2..." }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.selectOptions(within(dialog).getByRole("combobox", { name: /old primary host/i }), "d2");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Type web-1 to confirm" }), "web-1");
    const go = within(dialog).getByRole("button", { name: "Switch over" });
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.replica_reverse"]).toBeDefined());
    const body = runs["hyperv.replica_reverse"]!.body as { params: Record<string, unknown>; confirm?: string };
    expect(body.params).toMatchObject({ vmId: G1, peerDeviceId: "d2", switchOver: true });
  });
  it("refuses the switch-over in the dialog, and starts no job, when the fresh read shows the old primary still running", async () => {
    const runs = installSwitch({ mode: "primary", state: "prepared_for_failover", power: "running" });
    renderWithProviders(<ReplicationView device={HOST} vm={detail} />);
    await userEvent.click(await screen.findByRole("button", { name: "Planned failover, part 2..." }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.selectOptions(within(dialog).getByRole("combobox", { name: /old primary host/i }), "d2");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Type web-1 to confirm" }), "web-1");
    const go = within(dialog).getByRole("button", { name: "Switch over" });
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    expect(await within(dialog).findByText(/virtual machine on the primary is not off/)).toBeInTheDocument();
    expect(runs["hyperv.replica_reverse"]).toBeUndefined();
  });
  it("forces a cancel with the typed split-brain acknowledgement when the replica host is unreachable (F6)", async () => {
    const runs = install(vmReply());
    renderWithProviders(<PlannedDialog device={HOST} vm={detail} cancel onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await within(dialog).findByRole("option", { name: PEER.name });
    await userEvent.selectOptions(within(dialog).getByRole("combobox", { name: /replica host/i }), "d2");
    // A plain cancel asks for the VM name; there is no risk copy yet.
    expect(within(dialog).getByRole("textbox", { name: "Type web-1 to confirm" })).toBeInTheDocument();
    expect(within(dialog).queryByText(/runs two copies/i)).toBeNull();
    // Forcing shows the split-brain risk and makes the typed confirmation the acknowledgement.
    await userEvent.click(within(dialog).getByRole("checkbox", { name: /replica host is unreachable/i }));
    expect(within(dialog).getByText(/runs two copies/i)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Type SPLIT-BRAIN web-1 to confirm" }), "SPLIT-BRAIN web-1");
    const go = within(dialog).getByRole("button", { name: "Cancel the failover" });
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.replica_failover_planned"]).toBeDefined());
    const body = runs["hyperv.replica_failover_planned"]!.body as { params: Record<string, unknown>; confirm?: string; acks?: string[] };
    expect(body.confirm).toBe("hyperv.replica_failover_planned:web-1");
    expect(body.acks).toEqual(["SPLIT-BRAIN web-1"]);
    expect(body.params).toMatchObject({ mode: "cancel", peerDeviceId: "d2" });
  });
});

describe("the Replication section", () => {
  const hostReply: ReplicaStatus = {
    scope: "host", vm: null,
    host: { enabled: true, authentication: "kerberos", kerberosPort: 80, allowAnyServer: false, firewall: { present: true, enabled: false },
      authorizations: [{ primary: "easyrmm-hv.corp.example", storage: "D:\\Replicas", trustGroup: "EasyRMM" }], vms: [{ id: G1, name: "web-1", state: "replicating", mode: "replica", health: "warning", power: "off" }], fqdn: "easyrmm-hv.corp.example", truncated: false },
  };
  it("says what the organization allows, the host's settings and its replicated machines", async () => {
    install(hostReply, true);
    renderWithProviders(<ReplicaSection device={HOST} />);
    expect(await screen.findByText("easyrmm-hv.corp.example")).toBeInTheDocument();
    expect(screen.getByText("Kerberos, HTTP port 80")).toBeInTheDocument();
    expect(screen.getByText("Off")).toBeInTheDocument();
    expect(screen.getByText("web-1")).toBeInTheDocument();
    expect(await screen.findByText(/The organization has allowed it/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Allow this host to receive replicas..." })).toBeEnabled();
  });
  it("says it is off, links to the setting, and does not offer the set-up while the organization does not allow it", async () => {
    install(hostReply, false);
    renderWithProviders(<ReplicaSection device={HOST} />);
    expect(await screen.findByText("Replication is not allowed for this organization")).toBeInTheDocument();
    expect(screen.getByRole("link", { name: /Allow unencrypted Hyper-V replica/ })).toHaveAttribute("href", `/organizations/${HOST.organizationId}`);
    expect(screen.getByRole("button", { name: "Allow this host to receive replicas..." })).toBeDisabled();
  });
});

describe("stopping a host receiving replicas", () => {
  const hostReply = (extra: Partial<ReplicaHostStatus> = {}): ReplicaStatus => ({
    scope: "host", vm: null,
    host: {
      enabled: true, authentication: "kerberos", kerberosPort: 80, allowAnyServer: false, firewall: { present: true, enabled: true },
      authorizations: [{ primary: "easyrmm-hv2.corp.example", storage: "D:\\Replicas", trustGroup: "EasyRMM" }], vms: [], fqdn: "easyrmm-hv.corp.example", truncated: false, ...extra,
    },
  });
  const open = async () => {
    const button = await screen.findByRole("button", { name: "Stop receiving replicas..." });
    await userEvent.click(button);
    return screen.getByRole("dialog");
  };

  it("sends the typed confirmation and an operation ID, also without the organization's opt-in", async () => {
    const runs = install(hostReply(), false);
    renderWithProviders(<ReplicaSection device={HOST} />);
    const dialog = await open();
    await userEvent.type(within(dialog).getByRole("textbox"), "EASYRMM-HV");
    await userEvent.click(within(dialog).getByRole("button", { name: "Stop receiving" }));
    await waitFor(() => expect(runs["hyperv.replica_unconfigure_host"]).toBeDefined());
    const body = runs["hyperv.replica_unconfigure_host"]!.body as { params: Record<string, unknown>; confirm?: string };
    expect(body.confirm).toBe("hyperv.replica_unconfigure_host:EASYRMM-HV");
    expect(body.params).toMatchObject({ device: "EASYRMM-HV" });
    expect(body.params.opId).toBeDefined();
  });

  it("asks for a tick when the host says EasyRMM did not set its replication up, then sends it", async () => {
    const runs = install(hostReply({ authorizations: [] }));
    const sent: Record<string, unknown>[] = [];
    server.refuse = (params) => {
      sent.push(params);
      return params.notOurs !== true;
    };
    renderWithProviders(<ReplicaSection device={HOST} />);
    const dialog = await open();
    const button = within(dialog).getByRole("button", { name: "Stop receiving" });
    await userEvent.type(within(dialog).getByRole("textbox"), "EASYRMM-HV");
    await userEvent.click(button);
    const tick = await within(dialog).findByRole("checkbox");
    expect(within(dialog).getByText(/This will only turn the replication server off/)).toBeInTheDocument();
    expect(button).toBeDisabled();
    expect(sent[0]).not.toHaveProperty("notOurs");
    await userEvent.click(tick);
    await userEvent.click(button);
    await waitFor(() => expect(sent).toHaveLength(2));
    expect(sent[1]).toMatchObject({ device: "EASYRMM-HV", notOurs: true });
    expect(runs["hyperv.replica_unconfigure_host"]).toBeDefined();
  });

  it("names the replicas in the way, keeps the button off, and says what it keeps", async () => {
    install(hostReply({
      allowAnyServer: true,
      vms: [{ id: G1, name: "web-1", state: "replicating", mode: "replica", health: "normal", power: "off" }],
    }));
    renderWithProviders(<ReplicaSection device={HOST} />);
    const dialog = await open();
    expect(within(dialog).getByText(/Remove replication from these virtual machines first: web-1/)).toBeInTheDocument();
    expect(within(dialog).getByText(/settings that EasyRMM did not make/)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByRole("textbox"), "EASYRMM-HV");
    expect(within(dialog).getByRole("button", { name: "Stop receiving" })).toBeDisabled();
  });

  it("is not offered for a host that does not receive", async () => {
    install(hostReply({ enabled: false, authorizations: [] }));
    renderWithProviders(<ReplicaSection device={HOST} />);
    await screen.findByText("No");
    expect(screen.queryByRole("button", { name: "Stop receiving replicas..." })).toBeNull();
  });
});
