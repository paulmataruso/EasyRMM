import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Permission } from "../../../../../api/types";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { VmRow } from "../types";
import { ConsoleAction, GuestRdpAction, ConsoleAppAction, GuestRdpAppAction } from "./oneClick";
import { ConsoleRoute } from "./LaunchedConsole";
import { CAPABILITY_RELAY } from "./contract.gen";
import { readNoTemp } from "./tempAccount";
import { openFailure } from "./useOpenSession";
import { launchPath } from "./viewerLink";
import { ApiError } from "../../../../../api/client";

// The one-click session (ADR-0104, one-click): the VM menu opens the window at once, and the window opens the session itself, with
// the account the server chooses; it asks for a user name and a password only when none applies.

// guacamole-common-js draws on a canvas, which jsdom does not have; the fakes keep what the page asks of the client.
const fake = vi.hoisted(() => {
  const state = { client: null as null | { connectedWith?: string; onstatechange: ((s: number) => void) | null; tunnel: unknown }, tunnels: [] as { onclose: ((c: number, r: string) => void) | null }[] };
  class FakeDisplay {
    el = document.createElement("div");
    onresize: ((w: number, h: number) => void) | null = null;
    getElement() {
      return this.el;
    }
    getWidth() {
      return 1024;
    }
    getHeight() {
      return 768;
    }
    scale() {}
  }
  class FakeClient {
    display = new FakeDisplay();
    connectedWith: string | undefined;
    onstatechange: ((s: number) => void) | null = null;
    onerror: ((s: { code: number }) => void) | null = null;
    constructor(public tunnel: unknown) {
      state.client = this;
    }
    connect(data?: string) {
      this.connectedWith = data;
    }
    disconnect() {}
    getDisplay() {
      return this.display;
    }
    sendKeyEvent() {}
    sendMouseState() {}
  }
  class FakeMouse {
    onEach() {}
  }
  class FakeKeyboard {
    onkeydown = null;
    onkeyup = null;
    reset() {}
  }
  class FakeTunnel {
    state = 0;
    oninstruction = null;
    onstatechange = null;
    onerror = null;
    onclose: ((c: number, r: string) => void) | null = null;
    constructor() {
      state.tunnels.push(this);
    }
    connect() {}
    disconnect() {}
    sendMessage() {}
    isConnected() {
      return false;
    }
  }
  return { state, FakeTunnel, Guacamole: { Client: FakeClient, Mouse: FakeMouse, Keyboard: FakeKeyboard, Display: FakeDisplay, Parser: class {} } };
});
vi.mock("guacamole-common-js", () => ({ default: fake.Guacamole }));
vi.mock("../../../../../remote/guac/tunnel", () => ({ RelayTunnel: fake.FakeTunnel }));

const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const AGENT = { version: "1.0.0-rc.35", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-06T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, powerShell7: null };
const HOST = device("d1", "EASYRMM-HV", { platform: "windows", agent: { ...AGENT, accepts: ["job.pwsh", CAPABILITY_RELAY] } });
const vm: VmRow = {
  id: G1, name: "web-1", state: "running", generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false, biosSerial: "", macs: [],
};
const INFO = { enhancedMode: false, addresses: ["10.0.0.5"], prefixes: [24], stateOk: true, guestAddresses: ["10.77.0.11", "10.77.0.14"], guestSuggested: ["10.77.0.14"], guestPath: "ok" };
const SID = "33333333-3333-4333-8333-000000000001";
const result = (extra: object = {}) => ({ sessionId: SID, streamPath: `/api/v1/hyperv/relay/${SID}/stream`, ticket: "tk-1", expiresAt: "2026-12-06T10:00:30Z", takesOver: [], endsAt: "2026-12-06T18:00:00Z", idleMinutes: 30, ...extra });

interface Setup {
  open?: (req: FakeRequest) => ReturnType<typeof ok> | ReturnType<typeof fail>;
  info?: object | null;
  linked?: boolean;
  noSave?: boolean;
  extra?: Record<string, unknown>;
  /** The saved accounts that apply to the host and to the linked computer. */
  hostAccounts?: object[];
  guestAccounts?: object[];
}

function install(s: Setup = {}) {
  const perms: Permission[] = s.noSave ? ["device.remote_desktop", "hyperv.console"] : ["device.remote_desktop", "hyperv.console", "device.rdp_credentials.save"];
  const linked = { items: [{ hostId: "d1", hostName: "EASYRMM-HV", organizationId: "o", siteId: "s", vmId: G1, vmName: "web-1", state: "running", linkState: "linked", guest: { id: "g1", name: "WEB-1", platform: "windows" }, candidates: [], decidedAt: null, seenAt: "x" }] };
  return installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: perms, globalPermissions: perms })),
    "GET /devices/d1/saved-accounts/resolve": ok({ candidates: s.hostAccounts ?? [] }),
    "GET /devices/g1/saved-accounts/resolve": ok({ candidates: s.guestAccounts ?? [] }),
    "GET /hyperv/hosts/d1/guests": ok(s.linked ? linked : { items: [] }),
    "PUT /devices/d1/rdp-credentials": ok({ id: "55555555-5555-4555-8555-555555555555", deviceId: "d1", scope: "user", label: "x", domain: "", username: "x", createdAt: "x", lastUsedAt: null }),
    "PUT /devices/d1/rdp-credentials/:id/vm-console": ok({}),
    "PUT /devices/g1/rdp-credentials": ok({ id: "66666666-6666-4666-8666-666666666666", deviceId: "g1", scope: "user", label: "x", domain: "", username: "x", createdAt: "x", lastUsedAt: null }),
    "POST /devices/d1/winmod-read/:action": (req: FakeRequest) =>
      ok({ action: req.params.action, takenAt: "2026-12-06T10:00:00Z", stale: false, data: s.info === null ? null : (s.info ?? INFO), refreshing: false, offline: false }),
    "POST /hyperv/hosts/d1/vms/:vm/sessions": (req: FakeRequest) => (s.open ? s.open(req) : ok(result())),
    "DELETE /hyperv/hosts/d1/sessions/:id": noContent,
    ...(s.extra ?? {}),
  });
}

const launchUrl = (kind: "console" | "guest_rdp" = "console") => launchPath({ kind, deviceId: "d1", vmId: G1, vmName: "web-1", hostName: "EASYRMM-HV" });
const draw = (kind: "console" | "guest_rdp" = "console") => renderWithProviders(<ConsoleRoute />, launchUrl(kind));

let opened: { url: string; name: string }[];
let blocked = false;
beforeEach(() => {
  fake.state.client = null;
  fake.state.tunnels.length = 0;
  opened = [];
  blocked = false;
  window.localStorage.clear();
  window.history.replaceState(null, "", "/");
  vi.spyOn(window, "open").mockImplementation((url?: string | URL, name?: string) => {
    if (blocked) return null;
    opened.push({ url: String(url), name: String(name) });
    return { focus: vi.fn(), closed: false, location: { pathname: "", search: "", hash: "", assign: vi.fn() } } as unknown as Window;
  });
});
afterEach(() => {
  vi.restoreAllMocks();
});

describe("the window of a one-click console", () => {
  it("opens the session by itself with the account the server chooses, asks nothing, and connects with the ticket", async () => {
    const api = install();
    draw();
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    const body = api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body as { kind: string; credential: object; size: { width: number; height: number }; dpi: number };
    expect(body.kind).toBe("console");
    // Nothing is typed and nothing is chosen: the server picks the saved account, or a temporary one.
    expect(body.credential).toEqual({ auto: true });
    expect(body.size.width % 4).toBe(0);
    expect(body.size.height).toBeGreaterThanOrEqual(320);
    expect(screen.queryByRole("form", { name: "Sign in" })).toBeNull();
    expect(screen.queryByRole("dialog")).toBeNull();
    // The ticket is in no address and in no storage.
    expect(window.location.href).not.toContain("tk-1");
    expect(JSON.stringify({ ...window.localStorage })).not.toContain("tk-1");
  });

  it("reads the host's facts before a console opens, so the server can choose the enhanced session, and says the mode it opened", async () => {
    const api = install({ open: () => ok(result({ mode: "enhanced" })) });
    draw();
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    expect(api.callsTo("POST /devices/d1/winmod-read/:action").length).toBeGreaterThan(0);
    expect(api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body).not.toHaveProperty("basic");
    expect(screen.getByText(/Enhanced session: the display has the window's size/)).toBeInTheDocument();
  });

  it("opens the basic session once, with no click, when the enhanced one ends before it opened", async () => {
    let n = 0;
    const api = install({ open: () => ok(result({ sessionId: SID, mode: n++ === 0 ? "enhanced" : "basic" })) });
    draw();
    await waitFor(() => expect(fake.state.tunnels).toHaveLength(1));
    act(() => fake.state.tunnels[0]!.onclose?.(4012, ""));
    await waitFor(() => expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(2));
    const second = api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")[1]!.body as { basic?: boolean };
    expect(second.basic).toBe(true);
    expect(await screen.findByText(/Basic session: .*the enhanced session could not start/)).toBeInTheDocument();
    // A basic session that ends does not open another.
    await waitFor(() => expect(fake.state.tunnels.length).toBeGreaterThan(1));
    act(() => fake.state.tunnels.at(-1)!.onclose?.(4012, ""));
    await screen.findByRole("alert");
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(2);
  });

  it("does not fall back when the enhanced session had opened", async () => {
    const api = install({ open: () => ok(result({ mode: "enhanced" })) });
    draw();
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    act(() => fake.state.client?.onstatechange?.(3));
    act(() => fake.state.tunnels[0]!.onclose?.(4002, ""));
    await screen.findByRole("alert");
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(1);
  });

  it("asks for one user name and password when no account applies, sends them once and clears the password", async () => {
    let n = 0;
    const api = install({ open: () => (++n === 1 ? fail(409, "credential_needed", "No saved account applies here. Enter a user name and password.") : ok(result())) });
    draw();
    const form = await screen.findByRole("form", { name: "Sign in" });
    expect(within(form).getByText(/account of the Hyper-V host/)).toBeInTheDocument();
    // Only a user name, a password and an optional domain are asked.
    expect(within(form).getAllByRole("textbox").map((e) => (e as HTMLInputElement).type)).toEqual(["text", "text"]);
    await userEvent.type(within(form).getByLabelText(/^User name/), "hvadmin");
    await userEvent.type(within(form).getByLabelText(/^Password/), "s3cret-pw");
    await userEvent.type(within(form).getByLabelText(/Domain/), "HV1");
    await userEvent.click(within(form).getByRole("button", { name: "Open" }));
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    const typed = api.call("POST /hyperv/hosts/d1/vms/:vm/sessions", 1).body as { credential: object };
    expect(typed.credential).toEqual({ domain: "HV1", username: "hvadmin", password: "s3cret-pw" });
    expect(document.body.textContent).not.toContain("s3cret-pw");
  });

  it("keeps a typed host account for the host, marked for consoles, when asked, and opens with its id", async () => {
    let n = 0;
    const api = install({ open: () => (++n === 1 ? fail(409, "credential_needed", "x") : ok(result())) });
    draw();
    const form = await screen.findByRole("form", { name: "Sign in" });
    await userEvent.type(within(form).getByLabelText(/^User name/), "hvadmin");
    await userEvent.type(within(form).getByLabelText(/^Password/), "s3cret-pw");
    await userEvent.click(within(form).getByRole("checkbox", { name: /Save this account for next time/ }));
    await userEvent.click(within(form).getByRole("button", { name: "Open" }));
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    expect(api.call("PUT /devices/d1/rdp-credentials").body).toMatchObject({ username: "hvadmin", password: "s3cret-pw" });
    expect(api.call("PUT /devices/d1/rdp-credentials/:id/vm-console").body).toEqual({ allowed: true });
    expect((api.call("POST /hyperv/hosts/d1/vms/:vm/sessions", 1).body as { credential: object }).credential).toEqual({ savedId: "55555555-5555-4555-8555-555555555555" });
  });

  it("does not offer to keep the account to a person who may not save credentials", async () => {
    install({ noSave: true, open: () => fail(409, "credential_needed", "x") });
    draw();
    const form = await screen.findByRole("form", { name: "Sign in" });
    expect(within(form).queryByRole("checkbox")).toBeNull();
  });

  it("asks for an account in the window when the host cannot make a temporary one, and remembers that for a day", async () => {
    const api = install();
    draw();
    await waitFor(() => expect(fake.state.tunnels).toHaveLength(1));
    act(() => fake.state.tunnels[0]!.onclose?.(1008, "account_dc"));
    const form = await screen.findByRole("form", { name: "Sign in" });
    expect(within(form).getByText(/domain controller, which has no local accounts/)).toBeInTheDocument();
    expect(readNoTemp("d1")).toBe("account_dc");
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(1);
  });

  it("skips the temporary account for a host that refused one, and still lets a saved account win", async () => {
    window.localStorage.setItem("easyrmm.hyperv.console.no-temporary-account.d1", `account_dc@${Date.now()}`);
    const api = install();
    draw();
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    expect((api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body as { credential: object }).credential).toEqual({ auto: true, noTemporary: true });
    // A refusal older than a day is forgotten, so the next console tries again.
    window.localStorage.setItem("easyrmm.hyperv.console.no-temporary-account.d1", `account_dc@${Date.now() - 25 * 3600 * 1000}`);
    expect(readNoTemp("d1")).toBeNull();
  });

  it("asks again, in the window, when the host did not take the typed account", async () => {
    let n = 0;
    install({ open: () => (++n === 1 ? fail(409, "credential_needed", "x") : ok(result())) });
    draw();
    const form = await screen.findByRole("form", { name: "Sign in" });
    await userEvent.type(within(form).getByLabelText(/^User name/), "wrong");
    await userEvent.type(within(form).getByLabelText(/^Password/), "bad");
    await userEvent.click(within(form).getByRole("button", { name: "Open" }));
    await waitFor(() => expect(fake.state.tunnels).toHaveLength(1));
    act(() => fake.state.tunnels[0]!.onclose?.(1008, "host_auth_failed"));
    const again = await screen.findByRole("form", { name: "Sign in" });
    expect(within(again).getByText(/did not accept that account/)).toBeInTheDocument();
  });

  it("offers Try again and Use another account when the session ends, and starts over with the server's choice", async () => {
    const api = install();
    draw();
    await waitFor(() => expect(fake.state.tunnels).toHaveLength(1));
    act(() => fake.state.tunnels[0]!.onclose?.(4002, ""));
    expect(await screen.findByRole("alert")).toHaveTextContent("nothing was typed or clicked");
    await userEvent.click(screen.getByRole("button", { name: "Use another account" }));
    expect(await screen.findByRole("form", { name: "Sign in" })).toBeInTheDocument();
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(1);
  });

  it("warns before it takes another person's console over, and opens only after the person agrees", async () => {
    install({ open: () => ok(result({ takesOver: ["bob@example.com"] })) });
    draw();
    expect(await screen.findByText("Someone already has this console open")).toBeInTheDocument();
    expect(screen.getByText(/bob@example.com/)).toBeInTheDocument();
    expect(fake.state.client).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Open and disconnect them" }));
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
  });

  it("ends the waiting session when the warning is declined", async () => {
    const api = install({ open: () => ok(result({ takesOver: ["bob@example.com"] })) });
    draw();
    await userEvent.click(await screen.findByRole("button", { name: "Cancel" }));
    await waitFor(() => expect(api.callsTo("DELETE /hyperv/hosts/d1/sessions/:id")).toHaveLength(1));
    expect(api.call("DELETE /hyperv/hosts/d1/sessions/:id").path).toBe(`/hyperv/hosts/d1/sessions/${SID}`);
    expect(await screen.findByText("Nothing was opened.")).toBeInTheDocument();
    expect(fake.state.client).toBeNull();
  });

  it("says a refusal in one plain sentence with a Try again, never a second dialog", async () => {
    let n = 0;
    const api = install({ open: () => (++n === 1 ? fail(409, "vm_not_running", "x") : ok(result())) });
    draw();
    expect(await screen.findByText("The virtual machine is not running. Start it first.")).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Try again" }));
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(2);
  });

  it("reads the host's facts again and retries once when the server has none that are fresh", async () => {
    let n = 0;
    const api = install({ open: () => (++n === 1 ? fail(409, "console_info_needed", "x") : ok(result())) });
    draw("guest_rdp");
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(2);
  });

  it("is not a session for a link that names no virtual machine", async () => {
    install();
    renderWithProviders(<ConsoleRoute />, "/hyperv/sessions/new?open=1&kind=nope");
    expect(await screen.findByText("Cannot open this session")).toBeInTheDocument();
  });

  it("with a ticket in the address it shows that session and never opens another", async () => {
    const api = install();
    window.history.replaceState(null, "", "/hyperv/sessions/s1#ticket=abc");
    renderWithProviders(<ConsoleRoute />, `${launchUrl()}`);
    await waitFor(() => expect(screen.getByText("This session link has been used")).toBeInTheDocument());
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(0);
  });
});

describe("the window of a one-click remote desktop", () => {
  it("opens with the host's first address, the VM's own suggestion first, the default port and the server's account", async () => {
    const api = install({ linked: true });
    draw("guest_rdp");
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    const body = api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body as { kind: string; address: string; port: number; credential: object; confirm?: string };
    expect(body).toMatchObject({ kind: "guest_rdp", address: "10.77.0.14", port: 3389, credential: { auto: true } });
    expect(body.confirm).toBeUndefined();
  });

  it("asks for a user name and password for the virtual machine, and keeps them for the linked computer when asked", async () => {
    let n = 0;
    const api = install({ linked: true, open: () => (++n === 1 ? fail(409, "credential_needed", "x") : ok(result())) });
    draw("guest_rdp");
    const form = await screen.findByRole("form", { name: "Sign in" });
    expect(within(form).getByText("Enter an account of the virtual machine.")).toBeInTheDocument();
    await userEvent.type(within(form).getByLabelText(/^User name/), "guestadmin");
    await userEvent.type(within(form).getByLabelText(/^Password/), "g-pw");
    await userEvent.click(within(form).getByRole("checkbox", { name: /Save this account for next time/ }));
    await userEvent.click(within(form).getByRole("button", { name: "Open" }));
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    expect(api.call("PUT /devices/g1/rdp-credentials").body).toMatchObject({ username: "guestadmin", password: "g-pw" });
    // A guest's account is the computer's, never marked for consoles.
    expect(api.callsTo("PUT /devices/d1/rdp-credentials/:id/vm-console")).toHaveLength(0);
    expect((api.call("POST /hyperv/hosts/d1/vms/:vm/sessions", 1).body as { credential: object }).credential).toEqual({ savedId: "66666666-6666-4666-8666-666666666666" });
  });

  it("does not offer to keep the account of a virtual machine that is not a linked computer", async () => {
    install({ linked: false, open: () => fail(409, "credential_needed", "x") });
    draw("guest_rdp");
    const form = await screen.findByRole("form", { name: "Sign in" });
    expect(within(form).queryByRole("checkbox")).toBeNull();
  });

  it("says why no address is offered, and opens nothing", async () => {
    const api = install({ info: { ...INFO, guestAddresses: [], guestSuggested: [], guestPath: "no_host_path" } });
    draw("guest_rdp");
    expect(await screen.findByText(/no network connection to that virtual machine's switch/)).toBeInTheDocument();
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(0);
  });
});

describe("the question before a session with saved accounts", () => {
  const acct = (id: string, label: string, extra: object = {}) => ({ id, level: "site", levelName: "HQ", scope: "shared", label, domain: "CORP", username: "admin", ...extra });
  const A = "aaaaaaaa-1111-4111-8111-111111111111";
  const B = "bbbbbbbb-1111-4111-8111-111111111111";
  const sent = (api: ReturnType<typeof install>) => api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions").map((c) => (c.body as { credential: object }).credential);

  it("asks which account for a remote desktop, the default chosen, and keeps it for Try again", async () => {
    let n = 0;
    const api = install({ linked: true, guestAccounts: [acct(A, "First"), acct(B, "Second", { isDefault: false })], open: () => (++n === 1 ? fail(409, "vm_not_running", "x") : ok(result())) });
    draw("guest_rdp");
    const select = await screen.findByRole("combobox", { name: "Account" });
    expect(select).toHaveValue(A);
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(0);
    await userEvent.selectOptions(select, B);
    await userEvent.click(screen.getByRole("button", { name: "Connect" }));
    await userEvent.click(await screen.findByRole("button", { name: "Try again" }));
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    expect(sent(api)).toEqual([{ savedId: B }, { savedId: B }]);
  });

  it("takes a typed account in the window's own form, and asks again on Use another account", async () => {
    const api = install({ linked: true, guestAccounts: [acct(A, "First", { isDefault: true })] });
    draw("guest_rdp");
    await userEvent.selectOptions(await screen.findByRole("combobox", { name: "Account" }), "Type an account");
    await userEvent.click(screen.getByRole("button", { name: "Connect" }));
    const form = await screen.findByRole("form", { name: "Sign in" });
    await userEvent.type(within(form).getByLabelText(/^User name/), "me");
    await userEvent.type(within(form).getByLabelText(/^Password/), "pw");
    await userEvent.click(within(form).getByRole("button", { name: "Open" }));
    await waitFor(() => expect(fake.state.tunnels).toHaveLength(1));
    expect(sent(api)).toEqual([{ username: "me", password: "pw" }]);
    act(() => fake.state.tunnels[0]!.onclose?.(4002, ""));
    await userEvent.click(await screen.findByRole("button", { name: "Use another account" }));
    expect(await screen.findByRole("combobox", { name: "Account" })).toBeInTheDocument();
  });

  it("keeps a console one click with a single saved account", async () => {
    const api = install({ hostAccounts: [acct(A, "Host")] });
    draw();
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    expect(sent(api)).toEqual([{ auto: true }]);
  });

  it("asks which account for a console with more than one", async () => {
    const api = install({ hostAccounts: [acct(A, "Host"), acct(B, "Other")] });
    draw();
    await userEvent.click(await screen.findByRole("button", { name: "Connect" }));
    await waitFor(() => expect(fake.state.client?.connectedWith).toBe("tk-1"));
    expect(sent(api)).toEqual([{ savedId: A }]);
  });
});

describe("the VM menu's one click", () => {
  it("opens the console's window at once, with no dialog and nothing in the address but names and ids", async () => {
    install();
    const onClose = vi.fn();
    renderWithProviders(<ConsoleAction device={HOST} vm={vm} onClose={onClose} />);
    await waitFor(() => expect(onClose).toHaveBeenCalledTimes(1));
    expect(opened).toHaveLength(1);
    expect(opened[0]!.name).toBe(`easyrmm-session-hv-d1-${G1}-console`);
    const url = new URL(opened[0]!.url, "https://rmm.test");
    expect(url.pathname).toBe("/hyperv/sessions/new");
    expect(Object.fromEntries(url.searchParams)).toEqual({ open: "1", kind: "console", device: "d1", vmId: G1, vm: "web-1", host: "EASYRMM-HV" });
    expect(url.hash).toBe("");
    expect(screen.queryByRole("dialog")).toBeNull();
  });

  it("opens the remote desktop's window the same way", async () => {
    install();
    const onClose = vi.fn();
    renderWithProviders(<GuestRdpAction device={HOST} vm={vm} onClose={onClose} />);
    await waitFor(() => expect(onClose).toHaveBeenCalledTimes(1));
    expect(new URL(opened[0]!.url, "https://rmm.test").searchParams.get("kind")).toBe("guest_rdp");
  });

  it("gives one button when the browser blocks the window, and nothing else", async () => {
    install();
    blocked = true;
    const onClose = vi.fn();
    // Another VM, so that the window an earlier test opened for this one is not found and brought forward instead.
    renderWithProviders(<ConsoleAction device={HOST} vm={{ ...vm, id: "0a0a0a0a-1b15-4fac-9e7a-b443ea5dc3cf" }} onClose={onClose} />);
    const dialog = await screen.findByRole("dialog", { name: "Open web-1" });
    expect(within(dialog).getByText("Your browser blocked the window")).toBeInTheDocument();
    expect(onClose).not.toHaveBeenCalled();
    blocked = false;
    await userEvent.click(within(dialog).getByRole("button", { name: "Open the window" }));
    expect(opened).toHaveLength(1);
    expect(onClose).toHaveBeenCalledTimes(1);
  });
});

describe("the Remote Desktop app, second in the VM menu", () => {
  const file = (extra: object = {}) => ({ sessionId: SID, rdpFile: btoa("x"), fileName: "web-1.rdp", label: "web-1-3fa2", expiresAt: new Date(Date.now() + 120_000).toISOString(), endsAt: "2026-12-06T18:00:00Z", ...extra });

  beforeEach(() => {
    vi.spyOn(URL, "createObjectURL").mockImplementation(() => "blob:x");
    vi.spyOn(URL, "revokeObjectURL").mockImplementation(() => undefined);
    vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => undefined);
  });

  it("makes the console's file with a temporary account at once and shows the one-time password", async () => {
    const api = install({ open: () => ok(file({ account: "erdp-3fa2", password: "Zx9-one-time" })) });
    renderWithProviders(<ConsoleAppAction device={HOST} vm={vm} onClose={vi.fn()} />);
    const dialog = await screen.findByRole("dialog", { name: /Hyper-V VM Console \(\.RDP File\) of web-1/ });
    expect(await within(dialog).findByRole("region", { name: "One-time password" })).toBeInTheDocument();
    expect(api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body).toEqual({ front: "native", kind: "console", credential: { temporary: true } });
  });

  it("falls back to the app asking for an account of the host when the host cannot make a temporary one", async () => {
    let n = 0;
    const api = install({ open: () => (++n === 1 ? fail(409, "account_dc", "x") : ok(file())) });
    renderWithProviders(<ConsoleAppAction device={HOST} vm={vm} onClose={vi.fn()} />);
    const dialog = await screen.findByRole("dialog", { name: /Hyper-V VM Console \(\.RDP File\) of web-1/ });
    expect(await within(dialog).findByRole("region", { name: "The file was downloaded" })).toBeInTheDocument();
    expect(within(dialog).getByText(/asks for an account of the Hyper-V host/)).toBeInTheDocument();
    expect(api.call("POST /hyperv/hosts/d1/vms/:vm/sessions", 1).body).toEqual({ front: "native", kind: "console" });
  });

  it("makes the remote desktop file for the first address the host can prove, with no account sent", async () => {
    const api = install({ open: () => ok(file()) });
    renderWithProviders(<GuestRdpAppAction device={HOST} vm={vm} onClose={vi.fn()} />);
    const dialog = await screen.findByRole("dialog", { name: /Hyper-V Guest RDP \(\.RDP File\) of web-1/ });
    expect(await within(dialog).findByRole("region", { name: "The file was downloaded" })).toBeInTheDocument();
    expect(api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body).toEqual({ front: "native", kind: "guest_rdp", address: "10.77.0.14", port: 3389 });
  });

  it("says the contract's sentence for a refusal, and why when the host has no address", async () => {
    install({ open: () => fail(409, "native_off", "x") });
    renderWithProviders(<GuestRdpAppAction device={HOST} vm={vm} onClose={vi.fn()} />);
    expect(await screen.findByText(/turned off for this organization/)).toBeInTheDocument();
  });

  it("opens nothing when the host has no address to offer", async () => {
    const api = install({ info: { ...INFO, guestAddresses: [], guestSuggested: [], guestPath: "no_host_path" } });
    renderWithProviders(<GuestRdpAppAction device={HOST} vm={vm} onClose={vi.fn()} />);
    expect(await screen.findByText(/no network connection to that virtual machine's switch/)).toBeInTheDocument();
    expect(api.callsTo("POST /hyperv/hosts/d1/vms/:vm/sessions")).toHaveLength(0);
  });
});

describe("the sentences of a failed open", () => {
  it("names the step-up, the rights and the contract's refusals", () => {
    expect(openFailure(new ApiError(401, "step_up_required", "x"))).toMatch(/second factor/);
    expect(openFailure(new ApiError(403, "forbidden", "x"))).toMatch(/not allowed/);
    expect(openFailure(new ApiError(409, "relay_limit", "x"))).toMatch(/as many sessions open as it may/);
    expect(openFailure(new Error("net"))).toMatch(/online/);
  });
});
