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
import { codeText, stepText } from "./autoInstall";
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
const OPTIONS: InstallOptions = {
  vmId: G1, vmName: "web-1", vmState: "running", addresses: [{ url: "https://rmm.example.test", default: true }, { url: "https://10.0.0.5", default: false }],
  linked: null, online: false, open: null, last: null, windows: true, linux: true,
};
const PROBE = { osHint: "windows", guestName: "WEB-1", addresses: ["10.77.0.11"], verifiedAddresses: ["10.77.0.11"], hostPath: true, vmState: "running", contact: true };
const FP = "SHA256:AbCdEfGhIjKlMnOpQrStUvWxYz0123456789+/AbCdE";
const SSH_KEY = { address: "10.77.0.11", port: 22, banner: "SSH-2.0-OpenSSH_9.2p1 Debian-2+deb12u3", hostKey: FP };
const install = (over: Partial<Install> = {}): Install => ({
  id: IID, organizationId: "o1", siteId: "s1", hostId: "d1", hostName: "EASYRMM-HV", vmId: G1, vmName: "web-1", os: "windows", state: "installing", open: true,
  progressKnown: false, cleanupOffered: false, device: null, mine: true, createdAt: "2026-12-07T08:00:00Z", updatedAt: "2026-12-07T08:00:00Z", endedAt: null, ...over,
});

/** A run's ID is a path segment: the check of an address is "run-check-" and the address with its punctuation made safe. */
const URLS = ["https://rmm.example.test", "https://10.0.0.5"];
const runOf = (url: string) => `run-check-${url.replace(/[^a-z0-9]/gi, "_")}`;

interface Setup {
  options?: Partial<InstallOptions>;
  probe?: object;
  sshProbe?: object;
  sshProbeFails?: boolean;
  /** What each server address answers when the host checks it from inside the machine (the address is the key); an address not listed is green. */
  check?: Record<string, { ok: boolean; step?: string; code?: string; address?: string }>;
  /** The check refuses with account_needed while it carries no account of its own: no saved account applies. */
  noSavedAccount?: boolean;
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
    "POST /hyperv/hosts/d1/vms/:vm/agent-install/check": (req: FakeRequest) => {
      const b = req.body as { serverUrl: string; guestUser?: string; sshPrivateKey?: string; useAdAccount?: boolean };
      if (s.noSavedAccount && !b.guestUser && !b.sshPrivateKey && !b.useAdAccount) return fail(409, "account_needed", "x");
      return ok({ runId: runOf(b.serverUrl) });
    },
    "POST /hyperv/hosts/d1/vms/:vm/agent-install/ssh-probe": ok({ runId: "run-ssh" }),
    "GET /winmod/runs/:id": (req: FakeRequest) => {
      if (req.params.id === "run-ssh") {
        if (s.sshProbeFails) return ok({ runId: "run-ssh", status: "failed", ok: false, failure: { code: "target_not_vm_address", message: "x" }, finishedAt: "x" });
        return ok({ runId: "run-ssh", status: "succeeded", ok: true, data: s.sshProbe ?? SSH_KEY, finishedAt: "x" });
      }
      if (req.params.id === "run-probe") return ok({ runId: "run-probe", status: "succeeded", ok: true, data: s.probe ?? PROBE, finishedAt: "x" });
      if (req.params.id === "run-clean") return ok({ runId: "run-clean", status: "succeeded", ok: true, data: { ok: true, removed: 3 }, finishedAt: "x" });
      const url = ([...URLS].find((u) => runOf(u) === req.params.id) ?? "");
      const c = s.check?.[url] ?? { ok: true, step: "checked", address: "rmm.example.test:443" };
      return ok({ runId: req.params.id, status: "succeeded", ok: true, data: { ...c, vmId: G1, os: "windows" }, finishedAt: "x" });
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
const CHECK = "POST /hyperv/hosts/d1/vms/:vm/agent-install/check";
const INSTALL = "POST /hyperv/hosts/d1/vms/:vm/agent-install";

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

describe("the failure's words", () => {
  it("name a step in plain words, and a step it does not know spaced out", () => {
    expect(stepText("checking_route")).toBe("Reaching the EasyRMM server");
    expect(stepText("connecting")).toBe("Signing in to the machine");
    expect(stepText("some_new_step")).toBe("Some new step");
    expect(stepText("")).toBe("The check");
  });

  it("say the machine's network has no way out, and the one fix", () => {
    expect(codeText("guest_no_route")).toMatch(/network has no way out to the EasyRMM server\. Connect it to a network that routes to the server/);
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

  it("is one action: with a saved account it asks for nothing, checks the first address, and starts the install into the host's site", async () => {
    const api = setup();
    const dialog = await open();
    // No form: no account, no site, no address, no typed confirmation.
    const list = await within(dialog).findByRole("list", { name: "Steps of the install" });
    for (const s of STEPS) expect(list.textContent).toContain(s);
    expect(within(dialog).queryByRole("form", { name: "One more thing" })).toBeNull();
    const check = api.call(CHECK).body as Record<string, unknown>;
    expect(check).toEqual({ serverUrl: "https://rmm.example.test" });
    expect(api.callsTo(CHECK)).toHaveLength(1);
    const body = api.call(INSTALL).body as Record<string, unknown>;
    expect(body).toEqual({ checkRunId: "run-check-https___rmm_example_test", serverUrl: "https://rmm.example.test" });
    expect(within(dialog).getByText(/You can close this window/)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Cancel install" })).toBeInTheDocument();
  });

  it("uses the first address that tests green, and says nothing of the one before it", async () => {
    const api = setup({ check: { "https://rmm.example.test": { ok: false, step: "checking_route", code: "guest_no_route", address: "rmm.example.test:443" } } });
    const dialog = await open();
    await within(dialog).findByRole("list", { name: "Steps of the install" });
    expect(api.callsTo(CHECK).map((c) => (c.body as { serverUrl: string }).serverUrl)).toEqual(["https://rmm.example.test", "https://10.0.0.5"]);
    expect(api.call(INSTALL).body).toMatchObject({ serverUrl: "https://10.0.0.5", checkRunId: "run-check-https___10_0_0_5" });
  });

  it("names the step, the addresses tried and the one fix when no address works, and starts nothing", async () => {
    const red = (address: string) => ({ ok: false, step: "checking_route", code: "guest_no_route", address });
    const api = setup({ check: { "https://rmm.example.test": red("rmm.example.test:443"), "https://10.0.0.5": red("10.0.0.5:443") } });
    const dialog = await open();
    expect(await within(dialog).findByText("The install stopped at: Reaching the EasyRMM server")).toBeInTheDocument();
    expect(within(dialog).getByText(/Server addresses tried:/)).toBeInTheDocument();
    expect(within(dialog).getByText("https://rmm.example.test, https://10.0.0.5")).toBeInTheDocument();
    expect(within(dialog).getByText("10.0.0.5:443")).toBeInTheDocument();
    expect(within(dialog).getByText(/network has no way out to the EasyRMM server\. Connect it to a network that routes to the server/)).toBeInTheDocument();
    expect(within(dialog).getByText(/Nothing was written in the machine/)).toBeInTheDocument();
    expect(api.callsTo(INSTALL)).toHaveLength(0);
    // Try again runs the checks again.
    await userEvent.click(within(dialog).getByRole("button", { name: "Try again" }));
    await waitFor(() => expect(api.callsTo(CHECK)).toHaveLength(4));
  });

  it("stops at a wrong account without trying the other addresses", async () => {
    const api = setup({ check: { "https://rmm.example.test": { ok: false, step: "connecting", code: "guest_auth_failed" } } });
    const dialog = await open();
    expect(await within(dialog).findByText("The install stopped at: Signing in to the machine")).toBeInTheDocument();
    expect(within(dialog).getByText(/did not accept that account or password/)).toBeInTheDocument();
    expect(api.callsTo(CHECK)).toHaveLength(1);
  });

  it("names the other server that cannot be reached (EasyPatch's or MeshCentral's)", async () => {
    setup({ check: { "https://rmm.example.test": { ok: false, step: "checking_other_dns", code: "guest_no_dns", address: "easyrmm.example.com:443" }, "https://10.0.0.5": { ok: false, step: "checking_other_dns", code: "guest_no_dns", address: "easyrmm.example.com:443" } } });
    const dialog = await open();
    expect(await within(dialog).findByText("The install stopped at: Reaching the other servers the agents use")).toBeInTheDocument();
    expect(within(dialog).getByText("easyrmm.example.com:443")).toBeInTheDocument();
  });

  it("asks once for an account when none is saved, sends it with the check and the install, and keeps nothing", async () => {
    const api = setup({ noSavedAccount: true });
    const dialog = await open();
    const form = await within(dialog).findByRole("form", { name: "One more thing" });
    expect(within(form).getByText(/No saved account applies/)).toBeInTheDocument();
    expect(within(form).getByRole("button", { name: "Install" })).toBeDisabled();
    await userEvent.type(within(form).getByLabelText(/Account inside the machine/), ".\\Administrator");
    await userEvent.type(within(form).getByLabelText(/^Password/), "s3cret-PW");
    await userEvent.click(within(form).getByRole("button", { name: "Install" }));
    await within(dialog).findByRole("list", { name: "Steps of the install" });
    expect(api.callsTo(CHECK).at(-1)?.body).toMatchObject({ serverUrl: "https://rmm.example.test", guestUser: ".\\Administrator", guestPassword: "s3cret-PW" });
    expect(api.call(INSTALL).body).toMatchObject({ checkRunId: "run-check-https___rmm_example_test", guestUser: ".\\Administrator", guestPassword: "s3cret-PW" });
    expect(within(dialog).queryByDisplayValue("s3cret-PW")).toBeNull();
  });

  it("can sign in with the Active Directory account instead of a typed one", async () => {
    const api = setup({ noSavedAccount: true });
    api.on("GET /devices/:id/ad-account", ok({ applies: true, username: "CORP\\svc", level: "organization", ready: true }));
    const dialog = await open();
    const form = await within(dialog).findByRole("form", { name: "One more thing" });
    await userEvent.click(await within(form).findByRole("checkbox", { name: /Use the Active Directory account/ }));
    expect(within(form).queryByLabelText(/^Password/)).toBeNull();
    await userEvent.click(within(form).getByRole("button", { name: "Install" }));
    await within(dialog).findByRole("list", { name: "Steps of the install" });
    expect(api.call(INSTALL).body).toMatchObject({ useAdAccount: true });
    expect(api.call(INSTALL).body).not.toHaveProperty("guestPassword");
  });

  it("says in one sentence what the server refused, and offers another try", async () => {
    setup({ startError: fail(409, "vm_busy", "x") });
    const dialog = await open();
    expect(await within(dialog).findByText(/Hyper-V is still working on this virtual machine/)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Try again" })).toBeInTheDocument();
  });

  it("never shows the machine's own words", async () => {
    setup({ probe: { ...PROBE, guestName: "<img src=x onerror=alert(1)>", addresses: ["<script>x</script>"] } });
    const dialog = await open();
    await within(dialog).findByRole("list", { name: "Steps of the install" });
    expect(dialog.querySelector("img")).toBeNull();
    expect(dialog.querySelector("script")).toBeNull();
  });

  it("asks which system it is only when the machine does not say", async () => {
    const api = setup({ probe: { ...PROBE, osHint: "unknown" } });
    const dialog = await open();
    const sys = await within(dialog).findByLabelText(/System inside the machine/);
    expect(sys).toHaveValue("windows");
    expect(api.callsTo(CHECK)).toHaveLength(0);
    await userEvent.click(within(dialog).getByRole("button", { name: "Install" }));
    await within(dialog).findByRole("list", { name: "Steps of the install" });
    expect(api.call(CHECK).body).not.toHaveProperty("os");
  });

  it("shows no run when the VM has an agent already, and says which computer it is", async () => {
    const api = setup({ options: { blocked: "already_installed", linked: { id: "d9", name: "WEB-1" }, online: true } });
    const dialog = await open();
    expect(await within(dialog).findByText(/already has an EasyRMM agent\. It is the computer WEB-1/)).toBeInTheDocument();
    expect(api.callsTo(CHECK)).toHaveLength(0);
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/agent-install/probe")).toHaveLength(0);
  });

  describe("a Linux machine", () => {
    const linuxProbe = { ...PROBE, osHint: "linux" };

    it("reads the key of the first address the host can prove, and asks for the trust once", async () => {
      const api = setup({ probe: linuxProbe });
      const dialog = await open();
      expect(await within(dialog).findByText(FP)).toBeInTheDocument();
      expect(api.call("POST /hyperv/hosts/d1/vms/:vm/agent-install/ssh-probe").body).toEqual({ sshAddress: "10.77.0.11", sshPort: 22 });
      expect(within(dialog).getByText(/ssh-keygen -lf/)).toBeInTheDocument();
      expect(within(dialog).getByText(/proves nothing yet/)).toBeInTheDocument();
      const go = within(dialog).getByRole("button", { name: "Install" });
      expect(go).toBeDisabled();
      expect(api.callsTo(CHECK)).toHaveLength(0);
      await userEvent.click(within(dialog).getByLabelText("I checked this fingerprint"));
      await userEvent.click(go);
      await within(dialog).findByRole("list", { name: "Steps of the install" });
      // A saved account applies: no account was typed, and the key the person confirmed travels with the check and the install.
      expect(api.call(CHECK).body).toEqual({ serverUrl: "https://rmm.example.test", os: "linux", sshAddress: "10.77.0.11", sshHostKey: FP });
      expect(api.call(INSTALL).body).toMatchObject({ os: "linux", sshAddress: "10.77.0.11", sshHostKey: FP, checkRunId: "run-check-https___rmm_example_test" });
    });

    it("asks for the account in the same question when none is saved, with a key and a sudo password as options", async () => {
      const api = setup({ probe: linuxProbe, noSavedAccount: true });
      const dialog = await open();
      await within(dialog).findByText(FP);
      await userEvent.click(within(dialog).getByLabelText("I checked this fingerprint"));
      await userEvent.click(within(dialog).getByRole("button", { name: "Install" }));
      // The saved account was tried first and none applied: the account is the second and last question.
      await within(dialog).findByLabelText(/Account inside the machine/);
      await userEvent.type(within(dialog).getByLabelText(/Account inside the machine/), "hvtest");
      await userEvent.click(within(dialog).getByLabelText(/Log in with a private key instead/));
      await userEvent.type(within(dialog).getByLabelText(/^Private key/), "-----BEGIN OPENSSH PRIVATE KEY-----{enter}AAAA{enter}-----END OPENSSH PRIVATE KEY-----");
      await userEvent.type(within(dialog).getByLabelText(/Sudo password/), "sudo-PW");
      await userEvent.click(within(dialog).getByRole("button", { name: "Install" }));
      await within(dialog).findByRole("list", { name: "Steps of the install" });
      const body = api.callsTo(CHECK).at(-1)?.body as Record<string, unknown>;
      expect(body).toMatchObject({ os: "linux", sshAddress: "10.77.0.11", sshHostKey: FP, guestUser: "hvtest", sudoPassword: "sudo-PW" });
      expect(atob(body.sshPrivateKey as string)).toBe("-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----");
      // The key was read once, not again for each run.
      expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/agent-install/ssh-probe")).toHaveLength(1);
    });

    it("asks for the address when the host could prove none", async () => {
      const api = setup({ probe: { ...linuxProbe, verifiedAddresses: [] } });
      const dialog = await open();
      await userEvent.type(await within(dialog).findByLabelText(/Machine address \(SSH\)/), "10.77.0.11");
      await userEvent.click(within(dialog).getByRole("button", { name: "Install" }));
      expect(await within(dialog).findByText(FP)).toBeInTheDocument();
      expect(api.call("POST /hyperv/hosts/d1/vms/:vm/agent-install/ssh-probe").body).toEqual({ sshAddress: "10.77.0.11", sshPort: 22 });
    });

    it("says why the host would not connect", async () => {
      setup({ probe: linuxProbe, sshProbeFails: true });
      const dialog = await open();
      expect(await within(dialog).findByText("The install stopped at: Reading the machine's SSH key")).toBeInTheDocument();
      expect(within(dialog).getByText(/does not belong to this virtual machine/)).toBeInTheDocument();
      expect(within(dialog).queryByLabelText("I checked this fingerprint")).toBeNull();
    });

    it("shows a hostile banner as text", async () => {
      setup({ probe: linuxProbe, sshProbe: { ...SSH_KEY, banner: "<img src=x onerror=alert(1)>" } });
      const dialog = await open();
      expect(await within(dialog).findByText("<img src=x onerror=alert(1)>")).toBeInTheDocument();
      expect(dialog.querySelector("img")).toBeNull();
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
