import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { setStepUpHandler } from "../../../api/client";
import type { Permission } from "../../../api/types";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../../test/fakeApi";
import { device } from "../../../test/fixtures";
import { renderWithProviders } from "../../../test/render";
import { ConsoleDialog } from "../modules/hyperv/access/ConsoleDialog";
import { GuestRdpDialog } from "../modules/hyperv/access/GuestRdpDialog";
import { kindText } from "../modules/hyperv/access/SessionsList";
import { CAPABILITY_RELAY } from "../modules/hyperv/access/contract.gen";
import { CAPABILITY_RDP_RELAY } from "../modules/hyperv/access/native.gen";
import type { VmRow } from "../modules/hyperv/types";
import { NATIVE_ASKS, nativeFailure, withinText } from "./nativeApp";
import { CLIPBOARD_CLEAR_MS, PasswordPanel } from "./NativePanels";
import { offersRemoteDesktop, RemoteDesktopDialog, remoteDesktopReason } from "./RemoteDesktopDialog";

// The one Remote Desktop entry and its dialogs (ADR-0107, G6): the browser and the Remote Desktop app side by side, the
// download, the console's one-time password and the sessions list.

const AGENT = { version: "1.0.0-rc.35", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-06T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, powerShell7: null };
const WIN = device("d1", "FRONT-DESK", { platform: "windows", online: true, agent: { ...AGENT, accepts: ["job.pwsh", CAPABILITY_RDP_RELAY, CAPABILITY_RELAY] } });
const HOST = WIN;
const VM_ID = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const vm: VmRow = {
  id: VM_ID, name: "web-1", state: "running", generation: 2, version: "12.0", cpuCount: 2, cpuUsage: 0, memoryAssigned: 0, memoryDemand: 0, memoryStartup: 1 << 30,
  dynamicMemory: false, uptimeSeconds: 0, heartbeat: "", replicationHealth: "not_applicable", clustered: false, incomplete: false, busy: false, biosSerial: "", macs: [],
};
const SECRET = "Zx9-one-time-pw";

const answer = (extra: object = {}) => ({
  sessionId: "33333333-3333-4333-8333-000000000001",
  rdpFile: "full address:s:x\r\n",
  fileName: "front-desk-3fa2c1d0.rdp",
  label: "front-desk-3fa2c1d0",
  expiresAt: new Date(Date.now() + 120_000).toISOString(),
  endsAt: "2026-12-06T18:00:00Z",
  ...extra,
});

const session = (perms: Permission[]) => sessionView({ isSuperAdmin: false, permissions: perms, globalPermissions: perms });
const ALL: Permission[] = ["device.remote_desktop", "hyperv.console", "device.configure", "device.rdp_credentials.save"];

let saved: Blob[];
beforeEach(() => {
  saved = [];
  window.localStorage.clear();
  window.sessionStorage.clear();
  vi.spyOn(URL, "createObjectURL").mockImplementation((b) => {
    saved.push(b as Blob);
    return "blob:x";
  });
  vi.spyOn(URL, "revokeObjectURL").mockImplementation(() => undefined);
  vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => undefined);
});
afterEach(() => {
  vi.restoreAllMocks();
  vi.useRealTimers();
  setStepUpHandler(null);
});

function installDevice(extra: Record<string, unknown> = {}, perms: Permission[] = ALL) {
  return installFakeApi({
    ...baseRoutes(session(perms)),
    "GET /devices/d1/remote-desktop-app": ok({ available: true }),
    "GET /devices/d1/remote-desktop-app/sessions": ok({ items: [] }),
    "POST /devices/d1/remote-desktop-app": ok(answer()),
    ...extra,
  });
}

const dialogFor = () => screen.findByRole("dialog", { name: /Remote Desktop on FRONT-DESK/ });

describe("the device's one Remote Desktop dialog", () => {
  it("offers the browser and the Remote Desktop app side by side, and says in one line what the app asks for", async () => {
    installDevice();
    renderWithProviders(<RemoteDesktopDialog device={{ ...WIN, remoteAgent: true, remoteOnline: true }} onClose={vi.fn()} />);
    const dialog = await dialogFor();
    expect(within(dialog).getByRole("button", { name: "Open in the browser" })).toBeEnabled();
    await waitFor(() => expect(within(dialog).getByRole("button", { name: "Open in Remote Desktop app" })).toBeEnabled());
    expect(within(dialog).getByText(NATIVE_ASKS.device)).toBeInTheDocument();
    expect(NATIVE_ASKS.device).toMatch(/Windows sign-in/);
    expect(NATIVE_ASKS.device).toMatch(/Saved credentials work only in the browser/);
  });

  it("gives each disabled choice its own reason: MeshAgent offline for the browser, the server's sentence for the app", async () => {
    installDevice({ "GET /devices/d1/remote-desktop-app": ok({ available: false, code: "gateway_name_missing", text: "This server has no trusted web name for the Remote Desktop app yet. Add a public name with Let's Encrypt and try again." }) });
    renderWithProviders(<RemoteDesktopDialog device={{ ...WIN, remoteAgent: true, remoteOnline: false }} onClose={vi.fn()} />);
    const dialog = await dialogFor();
    expect(within(dialog).getByRole("button", { name: "Open in the browser" })).toBeDisabled();
    expect(within(dialog).getByText("Remote access is not connected.")).toBeInTheDocument();
    expect(await within(dialog).findByText(/no trusted web name/)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Open in Remote Desktop app" })).toBeDisabled();
  });

  it("disables the app for an agent without the capability, with the contract's sentence, and does not ask the server", async () => {
    const api = installDevice();
    const old = { ...WIN, agent: { ...AGENT, accepts: ["job.pwsh"] }, remoteAgent: true, remoteOnline: true };
    renderWithProviders(<RemoteDesktopDialog device={old} onClose={vi.fn()} />);
    const dialog = await dialogFor();
    expect(within(dialog).getByText(/agent is too old/)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Open in Remote Desktop app" })).toBeDisabled();
    expect(api.callsTo("GET /devices/d1/remote-desktop-app")).toHaveLength(0);
  });

  it("downloads the file, shows the label to check, the time to use it, the end time and the certificate line, with no password panel", async () => {
    const api = installDevice();
    renderWithProviders(<RemoteDesktopDialog device={{ ...WIN, remoteAgent: true, remoteOnline: true }} onClose={vi.fn()} />);
    const dialog = await dialogFor();
    const button = within(dialog).getByRole("button", { name: "Open in Remote Desktop app" });
    await waitFor(() => expect(button).toBeEnabled());
    await userEvent.click(button);
    const done = await within(dialog).findByRole("region", { name: "The file was downloaded" });
    expect(api.call("POST /devices/d1/remote-desktop-app").body).toEqual({});
    expect(saved).toHaveLength(1);
    expect(await saved[0]!.text()).toContain("full address");
    expect(within(done).getByText("front-desk-3fa2c1d0")).toBeInTheDocument();
    expect(within(done).getByText(/Use the file within 2 minutes/)).toBeInTheDocument();
    expect(within(done).getByText(/The session ends at the latest at/)).toBeInTheDocument();
    expect(within(done).getByText(/must trust this server's certificate/)).toBeInTheDocument();
    expect(within(dialog).queryByRole("region", { name: "One-time password" })).toBeNull();
    // The file holds the one-time token, so the page keeps nothing of it.
    expect(JSON.stringify(window.localStorage) + JSON.stringify(window.sessionStorage)).not.toContain("full address");
  });

  it("says plainly what to do when the step-up is not confirmed, and the server's own sentence for a refusal", async () => {
    installDevice({ "POST /devices/d1/remote-desktop-app": fail(403, "step_up_required", "Step-up required.") });
    renderWithProviders(<RemoteDesktopDialog device={{ ...WIN, remoteAgent: true, remoteOnline: true }} onClose={vi.fn()} />);
    // The provider registers the console's own step-up dialog when it mounts; this stands in for a person who gives up.
    setStepUpHandler(async () => false);
    const dialog = await dialogFor();
    const button = within(dialog).getByRole("button", { name: "Open in Remote Desktop app" });
    await waitFor(() => expect(button).toBeEnabled());
    await userEvent.click(button);
    expect(await within(dialog).findByText(/Confirm with your second factor/)).toBeInTheDocument();
    expect(saved).toHaveLength(0);

    installDevice({ "POST /devices/d1/remote-desktop-app": fail(409, "rdp_off", "x") });
    await userEvent.click(within(dialog).getByRole("button", { name: "Open in Remote Desktop app" }));
    expect(await within(dialog).findByText(/Remote Desktop is turned off on this computer/)).toBeInTheDocument();
    expect(nativeFailure(new (await import("../../../api/client")).ApiError(429, "rate_limited", "x"))).toMatch(/Too many files/);
  });

  it("asks for the step-up through the client's handler and then downloads", async () => {
    let first = true;
    const api = installDevice({ "POST /devices/d1/remote-desktop-app": () => (first ? ((first = false), fail(403, "step_up_required", "x")) : ok(answer())) });
    const asked = vi.fn(async () => true);
    renderWithProviders(<RemoteDesktopDialog device={{ ...WIN, remoteAgent: true, remoteOnline: true }} onClose={vi.fn()} />);
    setStepUpHandler(asked);
    const dialog = await dialogFor();
    const button = within(dialog).getByRole("button", { name: "Open in Remote Desktop app" });
    await waitFor(() => expect(button).toBeEnabled());
    await userEvent.click(button);
    expect(await within(dialog).findByRole("region", { name: "The file was downloaded" })).toBeInTheDocument();
    expect(asked).toHaveBeenCalledTimes(1);
    expect(api.callsTo("POST /devices/d1/remote-desktop-app")).toHaveLength(2);
  });

  it("lists the device's native sessions and ends one: the owner's own, or any for a manager", async () => {
    const mk = (id: string, mine: boolean, operator: string) => ({ id, operator, mine, state: "open", front: "native", createdAt: "2026-12-06T09:00:00Z", openedAt: "2026-12-06T09:01:00Z", closedAt: null, closeReason: null, endsAt: "2026-12-06T17:00:00Z" });
    const items = [mk("s-mine", true, "alex@example.com"), mk("s-other", false, "bob@example.com"), { ...mk("s-done", false, "carol@example.com"), state: "closed", closeReason: "client_closed" }];
    const api = installDevice({ "GET /devices/d1/remote-desktop-app/sessions": ok({ items }), "DELETE /remote-desktop-app/sessions/:id": noContent }, ["device.remote_desktop"]);
    renderWithProviders(<RemoteDesktopDialog device={{ ...WIN, remoteAgent: true, remoteOnline: true }} onClose={vi.fn()} />);
    const dialog = await dialogFor();
    expect(await within(dialog).findByText("alex@example.com")).toBeInTheDocument();
    // Without the right to configure, End is for the person's own session only; an ended one has none.
    expect(within(dialog).getAllByRole("button", { name: /^End the session of/ })).toHaveLength(1);
    expect(within(dialog).getByText("You closed the Remote Desktop app.")).toBeInTheDocument();
    await userEvent.click(within(dialog).getByRole("button", { name: "End the session of alex@example.com" }));
    await waitFor(() => expect(api.callsTo("DELETE /remote-desktop-app/sessions/:id")).toHaveLength(1));
    expect(api.call("DELETE /remote-desktop-app/sessions/:id").path).toBe("/remote-desktop-app/sessions/s-mine");
  });

  it("lets a manager end another person's session", async () => {
    const other = { id: "s-other", operator: "bob@example.com", mine: false, state: "open", front: "native", createdAt: "2026-12-06T09:00:00Z", openedAt: null, closedAt: null, closeReason: null };
    installDevice({ "GET /devices/d1/remote-desktop-app/sessions": ok({ items: [other] }) }, ["device.remote_desktop", "device.configure"]);
    renderWithProviders(<RemoteDesktopDialog device={{ ...WIN, remoteAgent: true, remoteOnline: true }} onClose={vi.fn()} />);
    const dialog = await dialogFor();
    expect(await within(dialog).findByRole("button", { name: "End the session of bob@example.com" })).toBeInTheDocument();
  });
});

describe("who sees the entry", () => {
  it("is for Windows devices the caller may open a remote desktop on; Linux and a caller without the right see none", () => {
    expect(offersRemoteDesktop(WIN)).toBe(true);
    expect(offersRemoteDesktop({ ...WIN, platform: "linux" })).toBe(false);
    expect(offersRemoteDesktop({ ...WIN, canDesktop: false })).toBe(false);
  });

  it("stays enabled while either choice can open: the app does not need MeshAgent, the browser does not need the capability", () => {
    expect(remoteDesktopReason({ ...WIN, remoteAgent: false, remoteOnline: false, remote: null })).toBeNull();
    expect(remoteDesktopReason({ ...WIN, agent: { ...AGENT, accepts: [] }, remoteAgent: true, remoteOnline: true, remote: null })).toBeNull();
    expect(remoteDesktopReason({ ...WIN, online: false, agent: { ...AGENT, accepts: [] }, remoteAgent: true, remoteOnline: false, remote: null })).toBe("The device is offline.");
  });
});

// ---- the VM dialogs ----

function installVm(extra: Record<string, unknown> = {}, perms: Permission[] = ALL) {
  return installFakeApi({
    ...baseRoutes(session(perms)),
    "GET /hyperv/hosts/d1/guests": ok({ items: [] }),
    "GET /devices/d1/rdp-credentials": ok({ credentials: [] }),
    "POST /devices/d1/winmod-read/:action": (req) =>
      ok({
        action: req.params.action, takenAt: "2026-12-06T10:00:00Z", stale: false, refreshing: false, offline: false,
        data: { listening: true, allowRule: true, allowScopeAny: true, enhancedMode: false, addresses: [], prefixes: [], stateOk: true, guestAddresses: ["10.77.0.11"], guestSuggested: ["10.77.0.11"], guestPath: "ok" },
      }),
    ...extra,
  });
}

describe("the VM dialogs' Open in Remote Desktop app", () => {
  it("downloads a console file with a temporary account, shows the password once, and keeps it out of the browser's storage", async () => {
    const api = installVm({ "POST /hyperv/hosts/d1/vms/:vm/sessions": ok(answer({ account: "erdp-3fa2", password: SECRET })) });
    const view = renderWithProviders(<ConsoleDialog device={HOST} vm={vm} onClose={vi.fn()} />);
    const dialog = await screen.findByRole("dialog", { name: /Console of web-1/ });
    expect(within(dialog).getByText(NATIVE_ASKS.console)).toBeInTheDocument();
    await userEvent.click(within(dialog).getByRole("button", { name: "Open in Remote Desktop app" }));
    const panel = await within(dialog).findByRole("region", { name: "One-time password" });
    expect(api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body).toEqual({ front: "native", kind: "console", credential: { temporary: true } });
    expect(within(panel).getByText("erdp-3fa2")).toBeInTheDocument();
    // Masked until Show.
    expect(within(panel).queryByText(SECRET)).toBeNull();
    await userEvent.click(within(panel).getByRole("button", { name: "Show" }));
    expect(within(panel).getByText(SECRET)).toBeInTheDocument();
    expect(within(panel).getByText(/Windows clipboard history/)).toBeInTheDocument();
    expect(within(panel).getByText(/Remember me/)).toBeInTheDocument();
    expect(within(panel).getByText(/stops working when the session ends, at the latest/)).toBeInTheDocument();
    expect(within(dialog).getByText(/Windows asks you to confirm/)).toBeInTheDocument();
    expect(JSON.stringify({ ...window.localStorage }) + JSON.stringify({ ...window.sessionStorage })).not.toContain(SECRET);
    // The page closes: the password is gone from the page.
    view.unmount();
    expect(screen.queryByText(SECRET)).toBeNull();
    expect(document.body.textContent).not.toContain(SECRET);
  });

  it("falls back to a host account with A8's reason when the host cannot make the temporary account, then downloads without one", async () => {
    let calls = 0;
    const api = installVm({
      "POST /hyperv/hosts/d1/vms/:vm/sessions": () => (++calls === 1 ? fail(409, "account_dc", "x") : ok(answer({ label: "web-1-host" }))),
    });
    renderWithProviders(<ConsoleDialog device={HOST} vm={vm} onClose={vi.fn()} />);
    const dialog = await screen.findByRole("dialog", { name: /Console of web-1/ });
    await userEvent.click(within(dialog).getByRole("button", { name: "Open in Remote Desktop app" }));
    expect(await within(dialog).findByText(/domain controller, which has no local accounts/)).toBeInTheDocument();
    expect(within(dialog).getByText(NATIVE_ASKS.hostAccount)).toBeInTheDocument();
    await userEvent.click(within(dialog).getByRole("button", { name: "Open in Remote Desktop app" }));
    expect(await within(dialog).findByRole("region", { name: "The file was downloaded" })).toBeInTheDocument();
    expect(api.call("POST /hyperv/hosts/d1/vms/:vm/sessions", 1).body).toEqual({ front: "native", kind: "console" });
    expect(within(dialog).queryByRole("region", { name: "One-time password" })).toBeNull();
  });

  it("downloads a guest file for the chosen address and port with no account sent, and says what the app asks for", async () => {
    const api = installVm({ "POST /hyperv/hosts/d1/vms/:vm/sessions": ok(answer({ label: "web-1-guest" })) });
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm} onClose={vi.fn()} />);
    const dialog = await screen.findByRole("dialog", { name: /Remote desktop to web-1 through the host/ });
    expect(within(dialog).getByText(NATIVE_ASKS.guest)).toBeInTheDocument();
    const button = within(dialog).getByRole("button", { name: "Open in Remote Desktop app" });
    await waitFor(() => expect(button).toBeEnabled());
    await userEvent.click(button);
    expect(await within(dialog).findByRole("region", { name: "The file was downloaded" })).toBeInTheDocument();
    expect(api.call("POST /hyperv/hosts/d1/vms/:vm/sessions").body).toEqual({ front: "native", kind: "guest_rdp", address: "10.77.0.11", port: 3389 });
  });

  it("shows the contract's plain sentence for a refusal of the file", async () => {
    installVm({ "POST /hyperv/hosts/d1/vms/:vm/sessions": fail(409, "native_off", "x") });
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm} onClose={vi.fn()} />);
    const dialog = await screen.findByRole("dialog", { name: /Remote desktop to web-1/ });
    const button = within(dialog).getByRole("button", { name: "Open in Remote Desktop app" });
    await waitFor(() => expect(button).toBeEnabled());
    await userEvent.click(button);
    expect(await within(dialog).findByText(/turned off for this organization/)).toBeInTheDocument();
  });

  it("keeps the saved sign-ins of the guest dialog beside the new button", async () => {
    installVm({
      "GET /hyperv/hosts/d1/guests": ok({ items: [{ vmId: VM_ID, linkState: "linked", guest: { id: "g1" } }] }),
      "GET /devices/g1/rdp-credentials": ok({ credentials: [{ id: "11111111-1111-4111-8111-111111111111", deviceId: "g1", scope: "user", label: "Guest admin", domain: "", username: "guestadmin", createdAt: "x", lastUsedAt: null, allowedForVmConsole: false }] }),
    });
    renderWithProviders(<GuestRdpDialog device={HOST} vm={vm} onClose={vi.fn()} />);
    const dialog = await screen.findByRole("dialog", { name: /Remote desktop to web-1/ });
    expect(await within(dialog).findByText("guestadmin")).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Open" })).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Open in Remote Desktop app" })).toBeInTheDocument();
  });
});

describe("the one-time password panel", () => {
  it("copies, then clears the clipboard after 60 seconds only if it still holds the password", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    let clip = "";
    const writeText = vi.fn(async (t: string) => void (clip = t));
    const readText = vi.fn(async () => clip);
    Object.defineProperty(navigator, "clipboard", { value: { writeText, readText }, configurable: true });
    render(<PasswordPanel account="erdp-1" password={SECRET} endsAt="2026-12-06T18:00:00Z" />);
    await user.click(screen.getByRole("button", { name: "Copy" }));
    expect(writeText).toHaveBeenCalledWith(SECRET);
    await act(async () => {
      await vi.advanceTimersByTimeAsync(CLIPBOARD_CLEAR_MS + 10);
    });
    expect(clip).toBe("");

    // Something else was copied since: it is left alone.
    clip = "";
    await user.click(screen.getByRole("button", { name: /Copied|Copy/ }));
    clip = "something else";
    await act(async () => {
      await vi.advanceTimersByTimeAsync(CLIPBOARD_CLEAR_MS + 10);
    });
    expect(clip).toBe("something else");
  });

  it("does nothing when the browser denies reading the clipboard", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    const writeText = vi.fn(async () => undefined);
    const readText = vi.fn(async () => {
      throw new Error("denied");
    });
    Object.defineProperty(navigator, "clipboard", { value: { writeText, readText }, configurable: true });
    render(<PasswordPanel password={SECRET} endsAt="2026-12-06T18:00:00Z" />);
    await user.click(screen.getByRole("button", { name: "Copy" }));
    await act(async () => {
      await vi.advanceTimersByTimeAsync(CLIPBOARD_CLEAR_MS + 10);
    });
    expect(readText).toHaveBeenCalled();
    expect(writeText).toHaveBeenCalledTimes(1);
  });
});

describe("the sessions lists and small texts", () => {
  it("names a native session's kind in the Hyper-V list", () => {
    expect(kindText({ kind: "console", front: "native" })).toBe("Console, Remote Desktop app");
    expect(kindText({ kind: "guest_rdp", front: "browser" })).toBe("Remote desktop");
    expect(kindText({ kind: "console" })).toBe("Console");
  });

  it("says the time to use the file in whole minutes", () => {
    expect(withinText(120)).toBe("2 minutes");
    expect(withinText(45)).toBe("45 seconds");
  });
});
