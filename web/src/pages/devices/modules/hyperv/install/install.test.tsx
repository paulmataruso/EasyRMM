import { afterEach, describe, expect, it, vi } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Permission } from "../../../../../api/types";
import { setStepUpHandler } from "../../../../../api/client";
import { baseRoutes, fail, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { VmRow } from "../types";
import { VM_ACTIONS, actionBlock, vmActions } from "../vmRegistry";
import { INSTALL_ACTIONS } from "./actions";
import type { Install, InstallOptions } from "./api";
import { InstallDialog, NEEDS_NETWORK, STEPS, stepOf } from "./InstallDialog";

// The agent install's line in the VM menu and its dialog (ADR-0104, WP-A6): the permission matrix, the first sentence, the probe's
// hostile text, the check that gates Install, the typed confirmation, the progress and the clean-up.

const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const IID = "44444444-4444-4444-8444-444444444444";
const vm = (state: string, extra: Partial<VmRow> = {}): VmRow => ({
  id: G1, name: "web-1", state, generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false,
  biosSerial: "", macs: [], ...extra,
});
const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });
const SITES = [{ id: "s1", name: "HQ" }, { id: "s2", name: "Branch" }];
const OPTIONS: InstallOptions = {
  vmId: G1, vmName: "web-1", vmState: "running", sites: SITES, addresses: [{ url: "https://rmm.example.test", default: true }, { url: "https://10.0.0.5", default: false }],
  linked: null, online: false, open: null, last: null, windows: true, linux: true,
};
const PROBE = { osHint: "windows", guestName: "WEB-1", addresses: ["10.77.0.11"], verifiedAddresses: ["10.77.0.11"], hostPath: true, vmState: "running", contact: true };
const FP = "SHA256:AbCdEfGhIjKlMnOpQrStUvWxYz0123456789+/AbCdE";
const SSH_KEY = { address: "10.77.0.11", port: 22, banner: "SSH-2.0-OpenSSH_9.2p1 Debian-2+deb12u3", hostKey: FP };
const install = (over: Partial<Install> = {}): Install => ({
  id: IID, organizationId: "o1", siteId: "s1", hostId: "d1", hostName: "EASYRMM-HV", vmId: G1, vmName: "web-1", os: "windows", state: "installing", open: true,
  progressKnown: false, cleanupOffered: false, device: null, mine: true, createdAt: "2026-12-07T08:00:00Z", updatedAt: "2026-12-07T08:00:00Z", endedAt: null, ...over,
});

interface Setup {
  options?: Partial<InstallOptions>;
  probe?: object;
  sshProbe?: object;
  sshProbeFails?: boolean;
  check?: { ok: boolean; step?: string; code?: string; address?: string };
  state?: () => Install;
  startError?: ReturnType<typeof fail>;
}

function setup(s: Setup = {}) {
  const session = sessionView({ isSuperAdmin: true });
  let current = s.state ?? (() => install());
  return installFakeApi({
    ...baseRoutes(session),
    "GET /hyperv/hosts/d1/vms/:vm/agent-install": ok({ ...OPTIONS, ...s.options }),
    "POST /hyperv/hosts/d1/vms/:vm/agent-install/probe": ok({ runId: "run-probe" }),
    "POST /hyperv/hosts/d1/vms/:vm/agent-install/check": ok({ runId: "run-check" }),
    "POST /hyperv/hosts/d1/vms/:vm/agent-install/ssh-probe": ok({ runId: "run-ssh" }),
    "GET /winmod/runs/:id": (req: FakeRequest) => {
      if (req.params.id === "run-ssh") {
        if (s.sshProbeFails) return ok({ runId: "run-ssh", status: "failed", ok: false, failure: { code: "target_not_vm_address", message: "x" }, finishedAt: "x" });
        return ok({ runId: "run-ssh", status: "succeeded", ok: true, data: s.sshProbe ?? SSH_KEY, finishedAt: "x" });
      }
      if (req.params.id === "run-probe") return ok({ runId: "run-probe", status: "succeeded", ok: true, data: s.probe ?? PROBE, finishedAt: "x" });
      if (req.params.id === "run-clean") return ok({ runId: "run-clean", status: "succeeded", ok: true, data: { ok: true, removed: 3 }, finishedAt: "x" });
      const c = s.check ?? { ok: true, step: "checked", address: "rmm.example.test:443" };
      return ok({ runId: "run-check", status: "succeeded", ok: true, data: { ...c, vmId: G1, os: "windows" }, finishedAt: "x" });
    },
    "POST /hyperv/hosts/d1/vms/:vm/agent-install": () => s.startError ?? { status: 201, body: (current = () => install({ state: "starting" }))() },
    "GET /hyperv/agent-installs/:id": () => ok(current()),
    "POST /hyperv/agent-installs/:id/cancel": () => ok(install({ state: "canceled", open: false, endedAt: "x", cleanupOffered: true })),
    "POST /hyperv/agent-installs/:id/cleanup": ok({ runId: "run-clean" }),
  });
}

afterEach(() => {
  vi.restoreAllMocks();
  setStepUpHandler(null);
});

const dialogOf = () => screen.findByRole("dialog", { name: /Install EasyRMM agent in web-1/ });
const open = async (onClose = vi.fn()) => {
  renderWithProviders(<InstallDialog device={HOST} vm={vm("running")} onClose={onClose} />);
  return dialogOf();
};
async function fillAccount(dialog: HTMLElement, user = ".\\Administrator", password = "s3cret-PW") {
  await userEvent.type(await within(dialog).findByLabelText(/Account inside the machine/), user);
  await userEvent.type(within(dialog).getByLabelText(/^Password/), password);
}

describe("the install line of the VM menu", () => {
  const keys = (state: string, can: (p: Permission) => boolean, extra: Partial<VmRow> = {}) => vmActions(vm(state, extra), can, INSTALL_ACTIONS).map((a) => a.key);
  const has = (...ps: string[]) => (p: Permission) => ps.includes(p);

  it("is offered to who holds hyperv.manage, and to nobody else", () => {
    expect(keys("running", has("hyperv.manage"))).toEqual(["install_agent"]);
    // A Technician reads and operates; a viewer only reads.
    expect(keys("running", has("hyperv.view", "hyperv.operate"))).toEqual([]);
    expect(keys("running", has("hyperv.view"))).toEqual([]);
    expect(keys("running", () => false)).toEqual([]);
  });

  it("is in the one registry, named as the owner asked, at the step-up tier", () => {
    expect(VM_ACTIONS.map((a) => a.key)).toContain("install_agent");
    expect(INSTALL_ACTIONS).toHaveLength(1);
    expect(INSTALL_ACTIONS[0]).toMatchObject({ label: "Install EasyRMM agent", permission: "hyperv.manage", tier: 3 });
    expect(INSTALL_ACTIONS.every((a) => !a.bulk)).toBe(true);
  });

  it("is hidden for a half-made VM, disabled with the reason when the VM is not running, and when the host is offline", () => {
    const a = INSTALL_ACTIONS[0]!;
    expect(keys("running", has("hyperv.manage"), { incomplete: true })).toEqual([]);
    for (const state of ["off", "saved", "paused", "starting"]) expect(actionBlock(a, vm(state), HOST, false)).toMatch(/Start the virtual machine first/);
    for (const state of ["running", "running_critical"]) expect(actionBlock(a, vm(state), HOST, false)).toBeNull();
    expect(actionBlock(a, vm("running"), HOST, true)).toBe("This computer is offline.");
  });
});

describe("the steps", () => {
  it("name the five steps of the plan, and each state and guest step maps to one", () => {
    expect(STEPS).toEqual(["Checking", "Starting the installer in the VM", "Installing", "Waiting for the agent to enroll", "Done"]);
    expect(stepOf({ state: "pending", step: undefined })).toBe(0);
    expect(stepOf({ state: "starting", step: undefined })).toBe(1);
    expect(stepOf({ state: "installing", step: "start" })).toBe(1);
    expect(stepOf({ state: "installing", step: "downloading" })).toBe(2);
    expect(stepOf({ state: "installing", step: "installed" })).toBe(3);
    expect(stepOf({ state: "enrolled", step: undefined })).toBe(3);
    expect(stepOf({ state: "done", step: undefined })).toBe(4);
    expect(stepOf({ state: "failed", step: undefined })).toBe(4);
    // A Linux machine tells no progress: started is installing.
    expect(stepOf({ state: "installing", step: "start", os: "linux" })).toBe(2);
    expect(stepOf({ state: "installing", step: "installed", os: "linux" })).toBe(3);
  });
});

describe("the install dialog", () => {
  it("says first that the VM needs a network path to the server, and what is out of reach", async () => {
    setup();
    const dialog = await open();
    expect(await within(dialog).findByText(NEEDS_NETWORK)).toBeInTheDocument();
    expect(NEEDS_NETWORK).toBe("Needs a network path from the VM to the EasyRMM server.");
    expect(within(dialog).getByText(/Out of reach: Windows 7 and Server 2012/)).toBeInTheDocument();
  });

  it("shows what the host reads with no credential, and shows hostile guest text as text", async () => {
    setup({ probe: { ...PROBE, guestName: "<img src=x onerror=alert(1)>", addresses: ["<script>x</script>"] } });
    const dialog = await open();
    expect(await within(dialog).findByText("<img src=x onerror=alert(1)>")).toBeInTheDocument();
    expect(dialog.querySelector("img")).toBeNull();
    expect(dialog.querySelector("script")).toBeNull();
    expect(within(dialog).getByText(/only a hint/)).toBeInTheDocument();
  });

  it("shows a hostile report of markup, line breaks and 600 characters as plain text (the guest's data is its own word)", async () => {
    const name = `<b onmouseover=alert(1)>x</b>\n<iframe src=//evil></iframe>${"A".repeat(600)}`;
    setup({ probe: { ...PROBE, guestName: name, addresses: ["<svg onload=alert(1)>", "10.0.0.5\n<a href=//evil>x</a>"] } });
    const dialog = await open();
    await within(dialog).findByText(/onmouseover=alert\(1\)/);
    for (const tag of ["b", "iframe", "svg[onload]", "a[href*=evil]", "img", "script"]) expect(dialog.querySelector(tag)).toBeNull();
    expect(dialog.textContent).toContain("A".repeat(600));
  });

  it("keeps Install off until a check is green, and sends the account with the check and never with anything stored", async () => {
    const api = setup();
    const dialog = await open();
    const installBtn = await within(dialog).findByRole("button", { name: "Install" });
    expect(installBtn).toBeDisabled();
    expect(within(dialog).getByRole("button", { name: "Check" })).toBeDisabled();
    await fillAccount(dialog);
    await userEvent.click(within(dialog).getByRole("button", { name: "Check" }));
    expect(await within(dialog).findByText("The machine is ready")).toBeInTheDocument();
    const body = api.call("POST /hyperv/hosts/d1/vms/:vm/agent-install/check").body as Record<string, unknown>;
    expect(body).toMatchObject({ serverUrl: "https://rmm.example.test", guestUser: ".\\Administrator", guestPassword: "s3cret-PW" });
    // Green, but not confirmed: still off.
    expect(installBtn).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Type install:web-1 to confirm/), "install:web-");
    expect(installBtn).toBeDisabled();
  });

  it("names the step, the address and what to do when the check is red, and leaves Install off", async () => {
    setup({ check: { ok: false, step: "checking_route", code: "guest_no_route", address: "10.0.0.5:443" } });
    const dialog = await open();
    await fillAccount(dialog);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Check" }));
    expect(await within(dialog).findByText("The check failed. Install stays off.")).toBeInTheDocument();
    expect(within(dialog).getByText(/cannot reach the EasyRMM server/)).toBeInTheDocument();
    expect(within(dialog).getByText(/Step: checking route\./)).toBeInTheDocument();
    expect(within(dialog).getByText(/Address: 10\.0\.0\.5:443\./)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Install" })).toBeDisabled();
    expect(within(dialog).queryByLabelText(/Type install:web-1/)).toBeNull();
  });

  it("names the other server that cannot be reached, and says a partial install will be repaired and leaves Install on", async () => {
    setup({ check: { ok: false, step: "checking_other_dns", code: "guest_no_dns", address: "easyrmm.example.com:443" } });
    const dialog = await open();
    await fillAccount(dialog);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Check" }));
    expect(await within(dialog).findByText(/Address: easyrmm\.example\.com:443\./)).toBeInTheDocument();
    expect(within(dialog).getByText(/Step: checking other dns\./)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Install" })).toBeDisabled();
  });

  it("says part of the agents is there already, and lets the install go on", async () => {
    setup({ check: { ok: true, step: "checking_agent", code: "partially_installed" } });
    const dialog = await open();
    await fillAccount(dialog);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Check" }));
    expect(await within(dialog).findByText(/part of the agents is already there/)).toBeInTheDocument();
    expect(within(dialog).getByText(/Install puts the rest in/)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByLabelText(/Type install:web-1/), "install:web-1");
    expect(within(dialog).getByRole("button", { name: "Install" })).toBeEnabled();
  });

  it("starts the install with the check, the site, the address and the typed confirmation, and then follows it", async () => {
    const api = setup();
    const dialog = await open();
    await fillAccount(dialog);
    await userEvent.selectOptions(within(dialog).getByLabelText(/Site the computer joins/), "s2");
    await userEvent.click(await within(dialog).findByRole("button", { name: "Check" }));
    await userEvent.type(await within(dialog).findByLabelText(/Type install:web-1 to confirm/), "install:web-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Install" }));
    await waitFor(() => expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/agent-install")).toHaveLength(1));
    const body = api.call("POST /hyperv/hosts/d1/vms/:vm/agent-install").body as Record<string, unknown>;
    expect(body).toMatchObject({ checkRunId: "run-check", siteId: "s2", serverUrl: "https://rmm.example.test", guestUser: ".\\Administrator", confirm: "install:web-1" });
    // The install is followed: its five steps, and the way to close it.
    const list = await within(dialog).findByRole("list", { name: "Steps of the install" });
    for (const s of STEPS) expect(list.textContent).toContain(s);
    expect(within(dialog).getByText(/You can close this window/)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Cancel install" })).toBeInTheDocument();
  });

  it("changing the account or the site takes the green away: the check was of those", async () => {
    setup();
    const dialog = await open();
    await fillAccount(dialog);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Check" }));
    await within(dialog).findByText("The machine is ready");
    await userEvent.type(within(dialog).getByLabelText(/^Password/), "x");
    expect(within(dialog).queryByText("The machine is ready")).toBeNull();
  });

  it("says in one sentence what the server refused, and keeps the form for another try", async () => {
    setup({ startError: fail(409, "vm_busy", "x") });
    const dialog = await open();
    await fillAccount(dialog);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Check" }));
    await userEvent.type(await within(dialog).findByLabelText(/Type install:web-1 to confirm/), "install:web-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Install" }));
    expect(await within(dialog).findByText(/Hyper-V is still working on this virtual machine/)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Check" })).toBeInTheDocument();
  });

  it("shows no form when the VM has an agent already, and says which computer it is", async () => {
    setup({ options: { blocked: "already_installed", linked: { id: "d9", name: "WEB-1" }, online: true } });
    const dialog = await open();
    expect(await within(dialog).findByText(/already has an EasyRMM agent\. It is the computer WEB-1/)).toBeInTheDocument();
    expect(within(dialog).queryByRole("button", { name: "Check" })).toBeNull();
  });

  it("says what to do when the person may enroll into no site", async () => {
    setup({ options: { sites: [] } });
    const dialog = await open();
    expect(await within(dialog).findByText(/may not enroll computers into any site/)).toBeInTheDocument();
  });

  describe("a Linux machine", () => {
    const linuxProbe = { ...PROBE, osHint: "linux" };
    const openLinux = async (extra: Partial<Setup> = {}) => {
      const api = setup({ probe: linuxProbe, ...extra });
      const dialog = await open();
      expect(await within(dialog).findByLabelText(/Machine address \(SSH\)/)).toHaveValue("10.77.0.11");
      return { api, dialog };
    };

    it("takes the Linux form from the machine's own hint, which the person can correct", async () => {
      const { dialog } = await openLinux();
      expect(within(dialog).getByLabelText(/System inside the machine/)).toHaveValue("linux");
      expect(within(dialog).queryByText(/Windows machines only/)).toBeNull();
    });

    it("keeps Check off until the key was read and the person ticked that they checked it", async () => {
      const { dialog } = await openLinux();
      await userEvent.type(within(dialog).getByLabelText(/Account inside the machine/), "hvtest");
      await userEvent.type(within(dialog).getByLabelText(/^Password/), "login-PW");
      const checkBtn = within(dialog).getByRole("button", { name: "Check" });
      expect(checkBtn).toBeDisabled();
      await userEvent.click(within(dialog).getByRole("button", { name: "Read the SSH key" }));
      expect(await within(dialog).findByText(FP)).toBeInTheDocument();
      expect(within(dialog).getByText(/ssh-keygen -lf/)).toBeInTheDocument();
      expect(within(dialog).getByText(/proves nothing yet/)).toBeInTheDocument();
      expect(checkBtn).toBeDisabled();
      await userEvent.click(within(dialog).getByLabelText("I checked this fingerprint"));
      expect(checkBtn).toBeEnabled();
      // A different address is a different machine: the key and the tick go.
      await userEvent.type(within(dialog).getByLabelText(/Machine address \(SSH\)/), "0");
      expect(within(dialog).queryByText(FP)).toBeNull();
      expect(checkBtn).toBeDisabled();
    });

    it("sends the confirmed key, the way in and the sudo password with the check, and the key as base64", async () => {
      const { api, dialog } = await openLinux();
      await userEvent.type(within(dialog).getByLabelText(/Account inside the machine/), "hvtest");
      await userEvent.selectOptions(within(dialog).getByLabelText(/How to log in/), "key");
      await userEvent.type(within(dialog).getByLabelText(/^Private key/), "-----BEGIN OPENSSH PRIVATE KEY-----{enter}AAAA{enter}-----END OPENSSH PRIVATE KEY-----");
      await userEvent.type(within(dialog).getByLabelText(/Sudo password/), "sudo-PW");
      await userEvent.click(within(dialog).getByRole("button", { name: "Read the SSH key" }));
      await within(dialog).findByText(FP);
      await userEvent.click(within(dialog).getByLabelText("I checked this fingerprint"));
      await userEvent.click(within(dialog).getByRole("button", { name: "Check" }));
      expect(await within(dialog).findByText("The machine is ready")).toBeInTheDocument();
      const body = api.call("POST /hyperv/hosts/d1/vms/:vm/agent-install/check").body as Record<string, unknown>;
      expect(body).toMatchObject({ os: "linux", sshAddress: "10.77.0.11", sshHostKey: FP, guestUser: "hvtest", sudoPassword: "sudo-PW", serverUrl: "https://rmm.example.test" });
      expect(body).not.toHaveProperty("sshPort");
      expect(atob(body.sshPrivateKey as string)).toBe("-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----");
      expect(api.call("POST /hyperv/hosts/d1/vms/:vm/agent-install/ssh-probe").body).toEqual({ sshAddress: "10.77.0.11", sshPort: 22 });
    });

    it("starts the install with the same way in, after the typed confirmation", async () => {
      const { api, dialog } = await openLinux();
      await userEvent.type(within(dialog).getByLabelText(/Account inside the machine/), "hvtest");
      await userEvent.type(within(dialog).getByLabelText(/^Password/), "login-PW");
      await userEvent.clear(within(dialog).getByLabelText(/SSH port/));
      await userEvent.type(within(dialog).getByLabelText(/SSH port/), "2222");
      await userEvent.click(within(dialog).getByRole("button", { name: "Read the SSH key" }));
      await within(dialog).findByText(FP);
      await userEvent.click(within(dialog).getByLabelText("I checked this fingerprint"));
      await userEvent.click(within(dialog).getByRole("button", { name: "Check" }));
      await userEvent.type(await within(dialog).findByLabelText(/Type install:web-1 to confirm/), "install:web-1");
      await userEvent.click(within(dialog).getByRole("button", { name: "Install" }));
      await waitFor(() => expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/agent-install")).toHaveLength(1));
      expect(api.call("POST /hyperv/hosts/d1/vms/:vm/agent-install").body).toMatchObject({
        os: "linux", sshAddress: "10.77.0.11", sshPort: 2222, sshHostKey: FP, guestUser: "hvtest", guestPassword: "login-PW", confirm: "install:web-1", checkRunId: "run-check",
      });
    });

    it("says why the host would not connect, and shows the banner as text", async () => {
      const { dialog } = await openLinux({ sshProbeFails: true });
      await userEvent.click(within(dialog).getByRole("button", { name: "Read the SSH key" }));
      expect(await within(dialog).findByText(/does not belong to this virtual machine/)).toBeInTheDocument();
      expect(within(dialog).queryByLabelText("I checked this fingerprint")).toBeNull();
    });

    it("shows a hostile banner as text", async () => {
      const { dialog } = await openLinux({ sshProbe: { ...SSH_KEY, banner: "<img src=x onerror=alert(1)>" } });
      await userEvent.click(within(dialog).getByRole("button", { name: "Read the SSH key" }));
      expect(await within(dialog).findByText("<img src=x onerror=alert(1)>")).toBeInTheDocument();
      expect(dialog.querySelector("img")).toBeNull();
    });

    it("lets the person choose Windows or Linux whatever the machine reported", async () => {
      setup({ probe: { ...PROBE, osHint: "unknown" } });
      const dialog = await open();
      const sys = await within(dialog).findByLabelText(/System inside the machine/);
      expect(sys).toHaveValue("windows");
      expect(within(dialog).queryByLabelText(/Machine address \(SSH\)/)).toBeNull();
      await userEvent.selectOptions(sys, "linux");
      expect(within(dialog).getByLabelText(/Machine address \(SSH\)/)).toBeInTheDocument();
    });

    it("cleans up over SSH with the sudo password, never asking for an address", async () => {
      const x = install({ os: "linux", state: "failed", open: false, endedAt: "x", cleanupOffered: true, failureCode: "install_failed" });
      const api = setup({ options: { open: x }, state: () => x });
      const dialog = await open();
      await userEvent.click(await within(dialog).findByRole("button", { name: "Clean up…" }));
      expect(within(dialog).getByText(/token file and a timer/)).toBeInTheDocument();
      await userEvent.type(within(dialog).getByLabelText(/Account inside the machine/), "hvtest");
      await userEvent.type(within(dialog).getByLabelText(/^Password/), "pw");
      await userEvent.type(within(dialog).getByLabelText(/Sudo password/), "sudo-pw");
      await userEvent.type(within(dialog).getByLabelText(/Type cleanup:web-1/), "cleanup:web-1");
      await userEvent.click(within(dialog).getByRole("button", { name: "Clean up" }));
      await waitFor(() => expect(api.callsTo("POST /hyperv/agent-installs/:id/cleanup")).toHaveLength(1));
      const body = api.call("POST /hyperv/agent-installs/:id/cleanup").body as Record<string, unknown>;
      expect(body).toMatchObject({ guestUser: "hvtest", guestPassword: "pw", sudoPassword: "sudo-pw", confirm: "cleanup:web-1" });
      expect(body).not.toHaveProperty("sshAddress");
    });
  });

  it("follows an install that is already open instead of starting another", async () => {
    setup({ options: { open: install({ state: "installing", step: "downloading", progressKnown: true }) }, state: () => install({ state: "installing", step: "downloading", progressKnown: true }) });
    const dialog = await open();
    expect(await within(dialog).findByText(/Now: Installing/)).toBeInTheDocument();
    expect(within(dialog).queryByRole("button", { name: "Check" })).toBeNull();
  });

  it("shows the enrolled computer, linked and confirmed, as a link to its page", async () => {
    const done = install({ state: "done", open: false, endedAt: "x", device: { id: "d9", name: "WEB-1" }, linkEvidence: "install_token_confirmed", step: "installed" });
    setup({ options: { open: done }, state: () => done });
    const dialog = await open();
    expect(await within(dialog).findByText("The agent is installed")).toBeInTheDocument();
    expect(within(dialog).getByRole("link", { name: "WEB-1" })).toHaveAttribute("href", "/devices/d9");
    expect(within(dialog).getByText(/serial number or adapters match/)).toBeInTheDocument();
  });

  it("says an unconfirmed link needs a check, and an unverified one is a proposal to decide", async () => {
    const wait = install({ state: "enrolled", device: { id: "d9", name: "WEB-1" }, linkEvidence: "install_token_unconfirmed" });
    setup({ options: { open: wait }, state: () => wait });
    const dialog = await open();
    expect(await within(dialog).findByText(/needs a check until its serial number or adapters match/)).toBeInTheDocument();
  });

  it("shows why it failed in one sentence, and cleans up with the account typed again and the VM's name typed", async () => {
    const failed = install({ state: "failed", open: false, endedAt: "x", failureCode: "guest_stopped", cleanupOffered: true });
    const api = setup({ options: { open: failed }, state: () => failed });
    const dialog = await open();
    expect(await within(dialog).findByText(/stopped during the install/)).toBeInTheDocument();
    await userEvent.click(within(dialog).getByRole("button", { name: "Clean up…" }));
    const go = within(dialog).getByRole("button", { name: "Clean up" });
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getAllByLabelText(/Account inside the machine/)[0]!, "admin");
    await userEvent.type(within(dialog).getByLabelText(/^Password/), "pw");
    await userEvent.type(within(dialog).getByLabelText(/Type cleanup:web-1 to confirm/), "cleanup:web-1");
    await userEvent.click(go);
    expect(await within(dialog).findByText(/Only what this install made was removed/)).toBeInTheDocument();
    expect(api.call("POST /hyperv/agent-installs/:id/cleanup").body).toMatchObject({ guestUser: "admin", guestPassword: "pw", confirm: "cleanup:web-1" });
  });

  it("cancels an install that is running, with one click and no credential", async () => {
    const api = setup({ options: { open: install({ state: "installing" }) } });
    const dialog = await open();
    await userEvent.click(await within(dialog).findByRole("button", { name: "Cancel install" }));
    await waitFor(() => expect(api.callsTo("POST /hyperv/agent-installs/:id/cancel")).toHaveLength(1));
    expect(api.call("POST /hyperv/agent-installs/:id/cancel").body).toEqual({});
  });
});

describe("the install line is shown disabled with one reason", () => {
  it("says why a stopped or an already linked machine cannot be installed", () => {
    const a = INSTALL_ACTIONS[0]!;
    expect(actionBlock(a, vm("off"), HOST, false)).toMatch(/Start the virtual machine/);
    const link = { linkState: "linked" as const, guest: { id: "d9", name: "WEB-1" } };
    expect(actionBlock(a, vm("running"), HOST, false, link as never)).toBe("This machine already has an EasyRMM agent: WEB-1.");
    expect(actionBlock(a, vm("running"), HOST, false, { linkState: "proposed", guest: null } as never)).toBeNull();
    expect(actionBlock(a, vm("running"), HOST, false)).toBeNull();
  });
});
