import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Permission } from "../../../../../api/types";
import { setStepUpHandler } from "../../../../../api/client";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { VmRow } from "../types";
import { VM_ACTIONS, actionBlock, vmActions } from "../vmRegistry";
import { ACCESS_ACTIONS, accessBlock } from "./actions";
import { ConsoleDialog, HOST_ACCOUNT_NOTE, RDP_FILE_NOTE, USE_ANOTHER_ACCOUNT, USE_TEMPORARY_ACCOUNT } from "./ConsoleDialog";
import { readNoTemp, TEMP_NOTE } from "./tempAccount";
import { CAPABILITY_RELAY } from "./contract.gen";
import { GuestRdpDialog, noAddressText } from "./GuestRdpDialog";
import { canEnd, SessionsSection, type AccessSession } from "./SessionsList";
import { OPENING_TEXT, openFailure, useCountdown } from "./useOpenSession";

// The VM menu's access lines, the two dialogs and the sessions list (ADR-0104, WP-A5). The browser specs in e2e-hyperv run the
// same in a real Chromium; these are the fast ones and carry the permission matrix.

const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
let opens = 0;
let SID = "";
const nextSid = () => {
  opens++;
  SID = `33333333-3333-4333-8333-${String(opens).padStart(12, "0")}`;
  return SID;
};
const vm = (state: string, extra: Partial<VmRow> = {}): VmRow => ({
  id: G1, name: "web-1", state, generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false,
  biosSerial: "", macs: [], ...extra,
});
const AGENT = { version: "1.0.0-rc.26", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-06T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, powerShell7: null };
const HOST = device("d1", "EASYRMM-HV", { platform: "windows", agent: { ...AGENT, accepts: ["job.pwsh", CAPABILITY_RELAY] } });
const OLD_HOST = device("d1", "EASYRMM-HV", { platform: "windows", agent: { ...AGENT, accepts: ["job.pwsh"] } });

const keys = (state: string, can: (p: Permission) => boolean) => vmActions(vm(state), can, ACCESS_ACTIONS).map((a) => a.key);

describe("the access lines of the VM menu", () => {
  it("offers the console to who holds the remote desktop right and hyperv.console, and the guest session to who holds the first", () => {
    const has = (...ps: string[]) => (p: Permission) => ps.includes(p);
    // Org and Site Administrator hold both; a Technician holds hyperv.console by no default; a viewer holds neither.
    expect(keys("running", has("device.remote_desktop", "hyperv.console"))).toEqual(["console", "guest_rdp"]);
    expect(keys("running", has("device.remote_desktop"))).toEqual(["guest_rdp"]);
    expect(keys("running", has("hyperv.console"))).toEqual([]);
    expect(keys("running", has("hyperv.view", "hyperv.operate", "hyperv.manage"))).toEqual([]);
    expect(keys("running", () => false)).toEqual([]);
  });

  it("puts the lines in the one registry, after the lifecycle's, at step-up tier", () => {
    expect(VM_ACTIONS.map((a) => a.key).slice(-4)).toEqual(["console", "guest_rdp", "install_agent", "guest_link"]);
    expect(ACCESS_ACTIONS.map((a) => a.tier)).toEqual([2, 2]);
    expect(ACCESS_ACTIONS.every((a) => !a.bulk)).toBe(true);
  });

  it("hides them for a VM a half-made creation left, and shows them for every other state", () => {
    const all = () => true;
    expect(vmActions(vm("off", { incomplete: true }), all, ACCESS_ACTIONS)).toEqual([]);
    expect(vmActions(vm("running", { clustered: true }), all, ACCESS_ACTIONS)).toHaveLength(2);
  });

  it("disables them, with the reason, when the VM is not running or paused, or the host's agent is too old", () => {
    const console_ = ACCESS_ACTIONS[0]!;
    for (const state of ["off", "saved", "starting", "stopping", "saving", "resuming"]) {
      expect(actionBlock(console_, vm(state), HOST, false)).toMatch(/Start the virtual machine first/);
    }
    for (const state of ["running", "running_critical", "paused"]) expect(actionBlock(console_, vm(state), HOST, false)).toBeNull();
    expect(actionBlock(console_, vm("running"), OLD_HOST, false)).toMatch(/agent is too old/);
    expect(accessBlock(vm("running"), device("d2", "NOAGENT", { agent: null }))).toMatch(/agent is too old/);
    // Tier 2 is also disabled while the host is offline, with the module's one sentence.
    expect(actionBlock(console_, vm("running"), HOST, true)).toBe("This computer is offline.");
  });
});

// ---- the dialogs ----

interface Setup {
  takesOver?: string[];
  credentials?: object[];
  info?: object;
  open?: (req: FakeRequest) => ReturnType<typeof ok> | ReturnType<typeof fail>;
  host?: typeof HOST;
  /** Further routes, and a session without the right to save credentials. */
  extra?: Record<string, unknown>;
  noSave?: boolean;
}

const INFO = {
  listening: true, allowRule: true, allowScopeAny: true, enhancedMode: false, addresses: ["10.0.0.5"], prefixes: [24], stateOk: true,
  guestAddresses: ["10.77.0.11", "10.77.0.14"], guestSuggested: ["10.77.0.14"], guestPath: "ok",
};
const SAVED = { id: "11111111-1111-4111-8111-111111111111", deviceId: "d1", scope: "user", label: "Host admin", domain: "HV1", username: "hvadmin", createdAt: "x", lastUsedAt: null, allowedForVmConsole: true };

function install(s: Setup = {}) {
  const session = s.noSave ? sessionView({ isSuperAdmin: false, permissions: ["device.remote_desktop", "hyperv.console"], globalPermissions: ["device.remote_desktop", "hyperv.console"] }) : sessionView({ isSuperAdmin: true, permissions: ["org.view", "device.remote_desktop", "hyperv.console", "device.rdp_credentials.save"] });
  return installFakeApi({
    ...baseRoutes(session),
    "GET /hyperv/hosts/d1/guests": ok({ items: [] }),
    ...(s.extra ?? {}),
    "GET /devices/d1/rdp-credentials": ok({ credentials: s.credentials ?? [SAVED, { ...SAVED, id: "22222222-2222-4222-8222-222222222222", label: "Not for consoles", username: "other", allowedForVmConsole: false }] }),
    "POST /devices/d1/winmod-read/:action": (req: FakeRequest) =>
      ok({ action: req.params.action, takenAt: "2026-12-06T10:00:00Z", stale: false, data: req.params.action === "hyperv.console_info" ? (s.info ?? INFO) : null, refreshing: false, offline: false }),
    "POST /hyperv/hosts/d1/vms/:vm/sessions": (req: FakeRequest) => {
      if (s.open) return s.open(req);
      const id = nextSid();
      return ok({ sessionId: id, streamPath: `/api/v1/hyperv/relay/${id}/stream`, ticket: "tk-1", expiresAt: "2026-12-06T10:00:30Z", takesOver: s.takesOver ?? [], endsAt: "2026-12-06T18:00:00Z", idleMinutes: 30 });
    },
    "DELETE /hyperv/hosts/d1/sessions/:id": noContent,
    "GET /hyperv/hosts/d1/vms/:vm/console.rdp": { status: 200, body: "full address:s:10.0.0.5\r\n" },
  });
}

let opened: { url: string; name: string }[];
let blocked = false;

beforeEach(() => {
  opened = [];
  blocked = false;
  window.localStorage.clear();
  vi.spyOn(window, "open").mockImplementation((url?: string | URL, name?: string) => {
    if (blocked) return null;
    opened.push({ url: String(url), name: String(name) });
    return { focus: vi.fn(), closed: false, location: { pathname: "", search: "", hash: "", assign: vi.fn() } } as unknown as Window;
  });
});
afterEach(() => {
  vi.restoreAllMocks();
  setStepUpHandler(null);
});

const onClose = vi.fn();
const dialogOf = (name: RegExp) => screen.findByRole("dialog", { name });

describe("the console dialog", () => {
  it("opens on one click with no form, says what a temporary account is, and states what the host knows", async () => {
    install();
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    expect(within(dialog).getByText(TEMP_NOTE)).toBeInTheDocument();
    expect(within(dialog).queryByLabelText(/User name/)).toBeNull();
    expect(within(dialog).queryByLabelText(/Password/)).toBeNull();
    expect(within(dialog).queryByText(HOST_ACCOUNT_NOTE)).toBeNull();
    expect(await within(dialog).findByText(/Hyper-V is listening on port 2179/)).toBeInTheDocument();
    expect(within(dialog).getByText(/from any address/)).toBeInTheDocument();
    expect(within(dialog).getByText(/Not tested from your computer/)).toBeInTheDocument();
    expect(within(dialog).getByText(RDP_FILE_NOTE)).toBeInTheDocument();
    expect(within(dialog).getByText(/publisher is unknown/)).toBeInTheDocument();
  });

  it("says the account is the host's, offers only saved accounts marked for consoles, when another account is asked for", async () => {
    install();
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(within(dialog).getByRole("button", { name: USE_ANOTHER_ACCOUNT }));
    expect(within(dialog).getByText(HOST_ACCOUNT_NOTE)).toBeInTheDocument();
    expect(await within(dialog).findByText("HV1\\hvadmin")).toBeInTheDocument();
    expect(within(dialog).queryByText("other")).toBeNull();
    // Going back to the temporary account is one click, and is offered because the person chose the form.
    await userEvent.click(within(dialog).getByRole("button", { name: USE_TEMPORARY_ACCOUNT }));
    expect(within(dialog).getByText(TEMP_NOTE)).toBeInTheDocument();
  });

  it("opens a window after one click and one request that carries no account and no password", async () => {
    const api = install();
    const done = vi.fn();
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={done} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Open" }));
    await waitFor(() => expect(opened).toHaveLength(1));
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(1);
    const body = api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body as Record<string, unknown>;
    expect(body).toMatchObject({ kind: "console", credential: { temporary: true }, dpi: 96 });
    expect(Object.keys(body.credential as object)).toEqual(["temporary"]);
    expect(JSON.stringify(body)).not.toMatch(/password|username|savedId/);
    const u = new URL(opened[0]!.url, "http://x");
    expect(u.searchParams.get("account")).toBe("a temporary account");
    expect(u.hash).toBe("#ticket=tk-1");
    expect(done).toHaveBeenCalled();
  });

  it("opens a window with the viewer's address after one request, a saved account's id and no password", async () => {
    const api = install();
    const done = vi.fn();
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={done} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(within(dialog).getByRole("button", { name: USE_ANOTHER_ACCOUNT }));
    await userEvent.click(await within(dialog).findByRole("button", { name: "Open" }));
    await waitFor(() => expect(opened).toHaveLength(1));
    const body = api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body as Record<string, unknown>;
    expect(body).toMatchObject({ kind: "console", credential: { savedId: SAVED.id }, dpi: 96 });
    expect(JSON.stringify(body)).not.toContain("password");
    const u = new URL(opened[0]!.url, "http://x");
    expect(u.pathname).toBe(`/hyperv/sessions/${SID}`);
    expect(u.searchParams.get("kind")).toBe("console");
    expect(u.searchParams.get("account")).toBe("HV1\\hvadmin");
    // The ticket rides in the fragment, never in the query.
    expect(u.search).not.toContain("tk-1");
    expect(u.hash).toBe("#ticket=tk-1");
    expect(opened[0]!.name).toContain(SID);
    expect(done).toHaveBeenCalled();
  });

  it("warns before it opens when another person has the console, and opens only after the person agrees", async () => {
    const api = install({ takesOver: ["bob@example.com"] });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Open" }));
    expect(await within(dialog).findByText(/Opening it will disconnect them\./)).toBeInTheDocument();
    expect(within(dialog).getByText(/bob@example.com/)).toBeInTheDocument();
    expect(opened).toHaveLength(0);
    await userEvent.click(within(dialog).getByRole("button", { name: "Open and disconnect them" }));
    await waitFor(() => expect(opened).toHaveLength(1));
    expect(api.callsTo("DELETE /hyperv/hosts/d1/sessions/:id")).toHaveLength(0);
  });

  it("ends the waiting session when the warning is declined, and when the dialog is closed with it showing", async () => {
    const api = install({ takesOver: ["bob@example.com"] });
    const done = vi.fn();
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={done} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Open" }));
    await userEvent.click(await within(dialog).findByRole("button", { name: "Cancel" }));
    await waitFor(() => expect(api.callsTo("DELETE /hyperv/hosts/d1/sessions/:id")).toHaveLength(1));
    expect(api.call("DELETE /hyperv/hosts/d1/sessions/:id").path).toBe(`/hyperv/hosts/d1/sessions/${SID}`);
    expect(opened).toHaveLength(0);
    // The form is back.
    expect(await within(dialog).findByRole("button", { name: "Open" })).toBeInTheDocument();
  });

  it("gives a button when the browser blocks the window", async () => {
    install();
    blocked = true;
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Open" }));
    expect(await within(dialog).findByText("Your browser blocked the window")).toBeInTheDocument();
    blocked = false;
    await userEvent.click(within(dialog).getByRole("button", { name: "Open the window" }));
    await waitFor(() => expect(opened).toHaveLength(1));
  });

  it("sends a typed account once, clears the password, and says a refusal in one plain sentence", async () => {
    const api = install({ credentials: [], open: () => fail(409, "host_auth_failed", "x") });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(within(dialog).getByRole("button", { name: USE_ANOTHER_ACCOUNT }));
    await userEvent.type(await within(dialog).findByLabelText(/User name/), "hvadmin");
    await userEvent.type(within(dialog).getByLabelText(/Password/), "s3cret");
    await userEvent.click(within(dialog).getByRole("button", { name: "Open" }));
    expect(await within(dialog).findByText(/did not accept that account/)).toBeInTheDocument();
    expect(within(dialog).getByLabelText(/Password/)).toHaveValue("");
    expect(api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body).toMatchObject({ credential: { username: "hvadmin", password: "s3cret" } });
  });

  it("asks for the second factor through the shared step-up and sends the request again", async () => {
    let tries = 0;
    const api = install({
      open: () => {
        tries++;
        const id = nextSid();
        return tries === 1 ? fail(403, "step_up_required", "Confirm.") : ok({ sessionId: id, streamPath: `/api/v1/hyperv/relay/${id}/stream`, ticket: "tk-2", expiresAt: "", takesOver: [], endsAt: "2026-12-06T18:00:00Z", idleMinutes: 30 });
      },
    });
    const asked = vi.fn().mockResolvedValue(true);
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    // The provider registers the console's own step-up dialog when it mounts; this stands in for it.
    setStepUpHandler(asked);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Open" }));
    await waitFor(() => expect(opened).toHaveLength(1));
    expect(asked).toHaveBeenCalledTimes(1);
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(2);
    // And without it the person is told what to do.
    expect(openFailure(new (await import("../../../../../api/client")).ApiError(403, "step_up_required", "x"))).toMatch(/second factor/);
  });

  it("downloads the .rdp file for the address in the box, with the chosen account's name and never a password", async () => {
    const api = install();
    const saved = vi.spyOn(URL, "createObjectURL").mockReturnValue("blob:x");
    vi.spyOn(URL, "revokeObjectURL").mockImplementation(() => undefined);
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(within(dialog).getByRole("button", { name: USE_ANOTHER_ACCOUNT }));
    await userEvent.click(await within(dialog).findByRole("button", { name: /Download .rdp file/ }));
    await waitFor(() => expect(api.callsTo("GET /hyperv/hosts/d1/vms/:vm/console.rdp")).toHaveLength(1));
    const q = api.call("GET /hyperv/hosts/d1/vms/:vm/console.rdp").query;
    expect(q.get("address")).toBe("10.0.0.5");
    expect(q.get("username")).toBe("HV1\\hvadmin");
    expect(q.has("password")).toBe(false);
    await waitFor(() => expect(saved).toHaveBeenCalled());
  });

  it("says when the host is offline or cannot say, instead of guessing", async () => {
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: true })),
      "GET /devices/d1/rdp-credentials": ok({ credentials: [] }),
      "POST /devices/d1/winmod-read/:action": ok({ action: "hyperv.console_info", takenAt: null, stale: false, data: null, refreshing: false, offline: true }),
    });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    expect(await within(dialog).findByText(/The host is offline, so it cannot say anything about port 2179/)).toBeInTheDocument();
  });

  it("shows the account form with the reason when the host cannot make a temporary account (a domain controller)", async () => {
    const api = install({ credentials: [], info: { ...INFO, tempAccountOk: false, tempAccountCode: "account_dc" } });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    expect(await within(dialog).findByText(/domain controller, which has no local accounts/)).toBeInTheDocument();
    expect(await within(dialog).findByLabelText(/User name/)).toBeInTheDocument();
    expect(within(dialog).getByText(HOST_ACCOUNT_NOTE)).toBeInTheDocument();
    // The host cannot, so there is no way back to the temporary account.
    expect(within(dialog).queryByRole("button", { name: USE_TEMPORARY_ACCOUNT })).toBeNull();
    expect(within(dialog).queryByText(TEMP_NOTE)).toBeNull();
    expect(within(dialog).getByRole("button", { name: "Open" })).toBeDisabled();
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(0);
  });

  it("falls back to the form with one plain sentence when the open is refused for the account, and remembers it", async () => {
    const api = install({ credentials: [], open: () => fail(409, "account_denied_network", "x") });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Open" }));
    expect(await within(dialog).findByText(/stops local accounts from signing in over the network/)).toBeInTheDocument();
    // The sentence is the reason, not a red error, and the form is there to fill.
    expect(within(dialog).queryByRole("alert")).toBeNull();
    expect(await within(dialog).findByLabelText(/User name/)).toBeInTheDocument();
    expect(readNoTemp("d1")).toBe("account_denied_network");
    expect(opened).toHaveLength(0);
    // The person may try the temporary account again, which forgets the remembered refusal.
    await userEvent.click(within(dialog).getByRole("button", { name: USE_TEMPORARY_ACCOUNT }));
    expect(within(dialog).getByText(TEMP_NOTE)).toBeInTheDocument();
    expect(readNoTemp("d1")).toBeNull();
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(1);
  });

  it("falls back for an agent that is too old without remembering it, and shows an unrelated refusal as an error", async () => {
    install({ credentials: [], open: () => fail(409, "agent_too_old", "x") });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Open" }));
    expect(await within(dialog).findByText(/agent is too old/)).toBeInTheDocument();
    expect(await within(dialog).findByLabelText(/User name/)).toBeInTheDocument();
    expect(readNoTemp("d1")).toBeNull();
  });

  it("shows another refusal as an error and keeps the one-click choice", async () => {
    install({ open: () => fail(409, "vm_busy", "x") });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(await within(dialog).findByRole("button", { name: "Open" }));
    expect(await within(dialog).findByRole("alert")).toBeInTheDocument();
    expect(within(dialog).getByText(TEMP_NOTE)).toBeInTheDocument();
    expect(within(dialog).queryByLabelText(/User name/)).toBeNull();
  });

  it("opens on the form when an earlier console of this host said it could not make a temporary account", async () => {
    window.localStorage.setItem("easyrmm.hyperv.console.no-temporary-account.d1", "account_refused");
    install({ credentials: [] });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    expect(await within(dialog).findByText(/would not make a temporary account/)).toBeInTheDocument();
    expect(await within(dialog).findByLabelText(/User name/)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: USE_TEMPORARY_ACCOUNT })).toBeInTheDocument();
    // A stored value that is not a refusal about accounts is ignored.
    window.localStorage.setItem("easyrmm.hyperv.console.no-temporary-account.d1", "<script>");
    expect(readNoTemp("d1")).toBeNull();
  });
});

describe("the guest remote desktop dialog", () => {
  it("lists the verified addresses, marks the suggested one and says to use the device's own Remote desktop for an enrolled guest", async () => {
    install();
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Remote desktop to web-1 through the host/);
    expect(within(dialog).getByText(/already an EasyRMM device, use its own Remote desktop/)).toBeInTheDocument();
    expect(await within(dialog).findByText("10.77.0.11")).toBeInTheDocument();
    expect(within(dialog).getByText("10.77.0.14")).toBeInTheDocument();
    expect(within(dialog).getAllByText("Suggested")).toHaveLength(1);
    expect(within(dialog).getByRole("radio", { name: /10\.77\.0\.14/ })).toBeChecked();
  });

  it("sends the address, the default port and the typed account", async () => {
    const api = install();
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Remote desktop to web-1 through the host/);
    await within(dialog).findByText("10.77.0.11");
    await userEvent.click(within(dialog).getByRole("radio", { name: /10\.77\.0\.11/ }));
    await userEvent.type(within(dialog).getByLabelText(/User name/), "guestadmin");
    await userEvent.type(within(dialog).getByLabelText(/Password/), "pw");
    await userEvent.click(within(dialog).getByRole("button", { name: "Open" }));
    await waitFor(() => expect(opened).toHaveLength(1));
    const body = api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body as Record<string, unknown>;
    expect(body).toMatchObject({ kind: "guest_rdp", address: "10.77.0.11", port: 3389, credential: { username: "guestadmin", password: "pw" } });
    expect(body).not.toHaveProperty("confirm");
  });

  it("reads the host's facts again and retries once when the server has none that are fresh, and stops after one retry", async () => {
    let opens = 0;
    install({
      open: () => {
        opens += 1;
        if (opens === 1) return fail(409, "console_info_needed", "x");
        const id = nextSid();
        return ok({ sessionId: id, streamPath: `/api/v1/hyperv/relay/${id}/stream`, ticket: "tk-1", expiresAt: "2026-12-06T10:00:30Z", takesOver: [], endsAt: "2026-12-06T18:00:00Z", idleMinutes: 30 });
      },
    });
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Remote desktop to web-1 through the host/);
    await within(dialog).findByText("10.77.0.11");
    await userEvent.type(within(dialog).getByLabelText(/User name/), "guestadmin");
    await userEvent.type(within(dialog).getByLabelText(/Password/), "pw");
    await userEvent.click(within(dialog).getByRole("button", { name: "Open" }));
    await waitFor(() => expect(opened).toHaveLength(1));
    expect(opens).toBe(2);
  });

  it("says the refusal in a sentence when the retry is refused too", async () => {
    let opens = 0;
    install({
      open: () => {
        opens += 1;
        return fail(409, "console_info_needed", "x");
      },
    });
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Remote desktop to web-1 through the host/);
    await within(dialog).findByText("10.77.0.11");
    await userEvent.type(within(dialog).getByLabelText(/User name/), "guestadmin");
    await userEvent.type(within(dialog).getByLabelText(/Password/), "pw");
    await userEvent.click(within(dialog).getByRole("button", { name: "Open" }));
    expect(await within(dialog).findByText(/try once more/)).toBeInTheDocument();
    expect(opens).toBe(2);
  });

  it("needs the port typed again for any other port, and refuses a port outside the range", async () => {
    const api = install();
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Remote desktop to web-1 through the host/);
    await within(dialog).findByText("10.77.0.11");
    await userEvent.type(within(dialog).getByLabelText(/User name/), "u");
    await userEvent.type(within(dialog).getByLabelText(/Password/), "p");
    const port = within(dialog).getByLabelText("Port");
    await userEvent.clear(port);
    await userEvent.type(port, "70000");
    expect(within(dialog).getByText("Use a port from 1 to 65535.")).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Open" })).toBeDisabled();
    await userEvent.clear(port);
    await userEvent.type(port, "3390");
    const open = within(dialog).getByRole("button", { name: "Open" });
    expect(open).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText("Type port:3390 to use this port"), "port:3390");
    expect(open).toBeEnabled();
    await userEvent.click(open);
    await waitFor(() => expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(1));
    expect(api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body).toMatchObject({ port: 3390, confirm: "port:3390" });
  });

  it("says why no address is offered", async () => {
    install({ info: { ...INFO, guestAddresses: [], guestSuggested: [], guestPath: "no_host_path" } });
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Remote desktop to web-1 through the host/);
    expect(await within(dialog).findByText(noAddressText("no_host_path"))).toBeInTheDocument();
    expect(noAddressText("none")).toMatch(/cannot see an address/);
    expect(within(dialog).getByRole("button", { name: "Open" })).toBeDisabled();
  });
});

// ---- the sessions list ----

const SESSION = (extra: Partial<AccessSession> = {}): AccessSession => ({
  id: "s1", vmId: G1, vmName: "web-1", kind: "console", state: "open", operator: "bob@example.com", mine: false, guestAddress: null, guestPort: null,
  createdAt: "2026-12-06T09:00:00Z", openedAt: "2026-12-06T09:00:05Z", closedAt: null, closeReason: null, endsAt: "2026-12-06T17:00:00Z", ...extra,
});

describe("the sessions list", () => {
  const render = (sessions: AccessSession[], permissions: Permission[]) => {
    const api = installFakeApi({ ...baseRoutes(sessionView({ isSuperAdmin: false, permissions, globalPermissions: permissions })), "DELETE /hyperv/hosts/d1/sessions/:id": noContent });
    renderWithProviders(<SessionsSection device={HOST} sessions={sessions} />);
    return api;
  };

  it("decides who may end a session: its opener, or a person who manages the host, and never one that has ended", () => {
    expect(canEnd({ mine: true, state: "open" }, false)).toBe(true);
    expect(canEnd({ mine: false, state: "open" }, false)).toBe(false);
    expect(canEnd({ mine: false, state: "pending" }, true)).toBe(true);
    expect(canEnd({ mine: true, state: "closed" }, true)).toBe(false);
  });

  it("shows who, which VM, the kind and the guest address, and ends a session for a manager", async () => {
    const api = render([SESSION(), SESSION({ id: "s2", kind: "guest_rdp", guestAddress: "10.77.0.11", guestPort: 3390, operator: "carol@example.com" })], ["hyperv.view", "hyperv.manage"]);
    expect(await screen.findByText("bob@example.com")).toBeInTheDocument();
    expect(screen.getByText("Console")).toBeInTheDocument();
    expect(screen.getByText("Remote desktop")).toBeInTheDocument();
    expect(screen.getByText("10.77.0.11:3390")).toBeInTheDocument();
    await userEvent.click(await screen.findByRole("button", { name: "End the console of web-1 by bob@example.com" }));
    await waitFor(() => expect(api.callsTo("DELETE /hyperv/hosts/d1/sessions/:id")).toHaveLength(1));
    expect(api.call("DELETE /hyperv/hosts/d1/sessions/:id").path).toBe("/hyperv/hosts/d1/sessions/s1");
  });

  it("offers End for the person's own session and not for another's when they do not manage the host", async () => {
    render([SESSION({ id: "mine", mine: true, operator: "alex@example.com" }), SESSION()], ["hyperv.view"]);
    expect(await screen.findByText("alex@example.com")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /^End the console of web-1 by alex@example.com/ })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /by bob@example.com/ })).toBeNull();
  });

  it("shows an ended session with the reason and no End", async () => {
    render([SESSION({ state: "closed", closedAt: "2026-12-06T09:30:00Z", closeReason: "device_moved", mine: true })], ["hyperv.view", "hyperv.manage"]);
    expect(await screen.findAllByText(/moved to another organization/)).not.toHaveLength(0);
    expect(screen.queryByRole("button", { name: /^End/ })).toBeNull();
  });
});

describe("the open's wait", () => {
  it("counts a window down from when it first shows", async () => {
    vi.useFakeTimers();
    let seen = -1;
    function Probe() {
      seen = useCountdown(5);
      return null;
    }
    renderWithProviders(<Probe />);
    expect(seen).toBe(5);
    await act(async () => {
      vi.advanceTimersByTime(3_000);
    });
    expect(seen).toBe(2);
    await act(async () => {
      vi.advanceTimersByTime(10_000);
    });
    expect(seen).toBe(0);
    vi.useRealTimers();
    expect(OPENING_TEXT).toBe("Connecting through the host… this can take up to 15 seconds");
  });
});

// ---- saved accounts: the same choice as a device's remote desktop (the host's for a console, the linked computer's for a guest) ----

const G_CRED = { id: "33333333-3333-4333-8333-333333333333", deviceId: "g1", scope: "user", label: "Guest admin", domain: "", username: "guestadmin", createdAt: "x", lastUsedAt: null };
const LINKED = { items: [{ hostId: "d1", hostName: "EASYRMM-HV", organizationId: "o", siteId: "s", vmId: G1, vmName: "web-1", state: "running", linkState: "linked", guest: { id: "g1", name: "WEB-1" }, candidates: [], decidedAt: null, seenAt: "x" }] };
const guestRoutes = (list: object[] = [G_CRED]) => ({
  "GET /hyperv/hosts/d1/guests": ok(LINKED),
  "GET /devices/g1/rdp-credentials": ok({ credentials: list }),
  "PUT /devices/g1/rdp-credentials": ok({ ...G_CRED, id: "44444444-4444-4444-8444-444444444444" }),
});
const SECRET = "Sup3r-secret-pw";

describe("saved accounts in the VM dialogs", () => {
  it("guest: offers the linked computer's saved credential, picks it by default and sends its id, never a password", async () => {
    const api = install({ extra: guestRoutes() });
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Remote desktop to web-1 through the host/);
    const radio = await within(dialog).findByRole("radio", { name: /Use the saved credential “Guest admin”/ });
    await waitFor(() => expect(radio).toBeChecked());
    await userEvent.click(within(dialog).getByRole("button", { name: "Open" }));
    await waitFor(() => expect(opened).toHaveLength(1));
    const body = api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body as Record<string, unknown>;
    expect(body.credential).toEqual({ savedId: G_CRED.id });
    expect(JSON.stringify(body)).not.toMatch(/password/);
  });

  it("guest: typing an account and ticking save keeps it for the linked computer, then opens with its id", async () => {
    const api = install({ extra: guestRoutes([]) });
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Remote desktop to web-1 through the host/);
    await within(dialog).findByText("10.77.0.11");
    await userEvent.type(within(dialog).getByLabelText(/User name/), "guestadmin");
    await userEvent.type(within(dialog).getByLabelText(/Password/), SECRET);
    await userEvent.click(await within(dialog).findByRole("checkbox", { name: /Save this account for next time/ }));
    await userEvent.click(within(dialog).getByRole("button", { name: "Open" }));
    await waitFor(() => expect(opened).toHaveLength(1));
    expect(api.call("PUT /devices/g1/rdp-credentials").body).toMatchObject({ username: "guestadmin", password: SECRET });
    const body = api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body as Record<string, unknown>;
    expect(body.credential).toEqual({ savedId: "44444444-4444-4444-8444-444444444444" });
    expect(JSON.stringify(body)).not.toContain(SECRET);
    expect(document.body.textContent).not.toContain(SECRET);
  });

  it("guest: a VM that is not a linked computer, or a person who may not save, is not offered the save tick", async () => {
    install();
    const first = renderWithProviders(<GuestRdpDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    let dialog = await dialogOf(/Remote desktop to web-1 through the host/);
    await within(dialog).findByText("10.77.0.11");
    expect(within(dialog).queryByRole("checkbox", { name: /Save this account/ })).not.toBeInTheDocument();
    first.unmount();
    install({ extra: guestRoutes([]), noSave: true });
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    dialog = await dialogOf(/Remote desktop to web-1 through the host/);
    await within(dialog).findByText("10.77.0.11");
    expect(within(dialog).queryByRole("checkbox", { name: /Save this account/ })).not.toBeInTheDocument();
  });

  it("console: the typed host account can be saved, marked for consoles, and opened by id", async () => {
    const api = install({ credentials: [], extra: { "PUT /devices/d1/rdp-credentials": ok({ ...SAVED, id: "55555555-5555-4555-8555-555555555555" }), "PUT /devices/d1/rdp-credentials/:id/vm-console": noContent } });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(await within(dialog).findByRole("button", { name: USE_ANOTHER_ACCOUNT }));
    await userEvent.type(await within(dialog).findByLabelText(/User name/), "hvadmin");
    await userEvent.type(within(dialog).getByLabelText(/Password/), SECRET);
    await userEvent.click(within(dialog).getByRole("checkbox", { name: /Save this account for next time/ }));
    await userEvent.click(within(dialog).getByRole("button", { name: "Open" }));
    await waitFor(() => expect(opened).toHaveLength(1));
    expect(api.call("PUT /devices/d1/rdp-credentials").body).toMatchObject({ username: "hvadmin", password: SECRET });
    expect(api.call("PUT /devices/d1/rdp-credentials/:id/vm-console").body).toEqual({ allowed: true });
    const body = api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body as Record<string, unknown>;
    expect(body.credential).toEqual({ savedId: "55555555-5555-4555-8555-555555555555" });
    expect(JSON.stringify(body)).not.toContain(SECRET);
  });

  it("console: a refused save shows the reason and opens nothing", async () => {
    install({ credentials: [], extra: { "PUT /devices/d1/rdp-credentials": fail(403, "forbidden", "Not allowed.") } });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm("running")} onClose={onClose} />);
    const dialog = await dialogOf(/Console of web-1/);
    await userEvent.click(await within(dialog).findByRole("button", { name: USE_ANOTHER_ACCOUNT }));
    await userEvent.type(await within(dialog).findByLabelText(/User name/), "hvadmin");
    await userEvent.type(within(dialog).getByLabelText(/Password/), SECRET);
    await userEvent.click(within(dialog).getByRole("checkbox", { name: /Save this account for next time/ }));
    await userEvent.click(within(dialog).getByRole("button", { name: "Open" }));
    expect(await within(dialog).findByRole("alert")).toBeInTheDocument();
    expect(opened).toHaveLength(0);
  });
});
