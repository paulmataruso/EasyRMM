import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { setStepUpHandler } from "../../../api/client";
import type { Permission } from "../../../api/types";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../../test/fakeApi";
import { device } from "../../../test/fixtures";
import { renderWithProviders } from "../../../test/render";
import { kindText, fromText } from "../modules/hyperv/access/SessionsList";
import { CAPABILITY_RELAY } from "../modules/hyperv/access/contract.gen";
import { CAPABILITY_RDP_RELAY } from "../modules/hyperv/access/native.gen";
import { NATIVE_ASKS, nativeFailure, rdpFileBytes, withinText } from "./nativeApp";
import { CLIPBOARD_CLEAR_MS, PasswordPanel } from "./NativePanels";
import { offersRemoteDesktop, RemoteDesktopAppDialog, remoteDesktopReason } from "./RemoteDesktopDialog";

// The Remote Desktop app (ADR-0107, G6), the second way of the one Remote Desktop entry: the download, the file's bytes, the
// console's one-time password and the sessions list. The VM menu's two lines for it are in hyperv/access/launch.test.tsx.

const AGENT = { version: "1.0.0-rc.35", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-06T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, powerShell7: null };
const WIN = device("d1", "FRONT-DESK", { platform: "windows", online: true, agent: { ...AGENT, accepts: ["job.pwsh", CAPABILITY_RDP_RELAY, CAPABILITY_RELAY] } });
const SECRET = "Zx9-one-time-pw";

/** The file as the server sends it: UTF-16LE with a byte order mark, base64 in the JSON. */
function utf16le(text: string): string {
  const bytes = [0xff, 0xfe];
  for (const ch of text) {
    const c = ch.charCodeAt(0);
    bytes.push(c & 0xff, c >> 8);
  }
  return btoa(String.fromCharCode(...bytes));
}

const answer = (extra: object = {}) => ({
  sessionId: "33333333-3333-4333-8333-000000000001",
  rdpFile: utf16le("full address:s:x\r\n"),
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

const dialogFor = () => screen.findByRole("dialog", { name: /Remote Desktop app: FRONT-DESK/ });
const DEV = { ...WIN, remoteAgent: true, remoteOnline: true };

describe("the file's bytes", () => {
  it("decodes the base64 the server sends to the UTF-16LE bytes of the file, byte order mark first", () => {
    const bytes = rdpFileBytes(utf16le("full address:s:x\r\n"));
    expect([bytes[0], bytes[1]]).toEqual([0xff, 0xfe]);
    expect(new TextDecoder("utf-16le").decode(bytes.slice(2))).toBe("full address:s:x\r\n");
    expect(bytes.length).toBe(2 + 2 * "full address:s:x\r\n".length);
  });
});

describe("the Remote Desktop app dialog of a device", () => {
  it("makes the file at once, saves the file's bytes, and shows the label to check, the time to use it and the certificate line", async () => {
    const api = installDevice();
    renderWithProviders(<RemoteDesktopAppDialog device={DEV} onClose={vi.fn()} />);
    const dialog = await dialogFor();
    const done = await within(dialog).findByRole("region", { name: "The file was downloaded" });
    expect(api.call("POST /devices/d1/remote-desktop-app").body).toEqual({});
    expect(within(dialog).getByText(NATIVE_ASKS.device)).toBeInTheDocument();
    expect(saved).toHaveLength(1);
    expect(saved[0]!.type).toBe("application/x-rdp");
    // Saved as the bytes the server made, not as the text of its base64.
    const bytes = new Uint8Array(await saved[0]!.arrayBuffer());
    expect([bytes[0], bytes[1]]).toEqual([0xff, 0xfe]);
    expect(within(done).getByText("front-desk-3fa2c1d0")).toBeInTheDocument();
    expect(within(done).getByText(/Use the file within 2 minutes/)).toBeInTheDocument();
    expect(within(done).getByText(/The session ends at the latest at/)).toBeInTheDocument();
    expect(within(done).getByText(/must trust this server's certificate/)).toBeInTheDocument();
    expect(within(dialog).queryByRole("region", { name: "One-time password" })).toBeNull();
    // The file holds the one-time token, so the page keeps nothing of it.
    expect(JSON.stringify(window.localStorage) + JSON.stringify(window.sessionStorage)).not.toContain("full address");
  });

  it("says why it cannot open, with the server's sentence, and makes no file", async () => {
    installDevice({ "GET /devices/d1/remote-desktop-app": ok({ available: false, code: "gateway_name_missing", text: "This server has no trusted web name for the Remote Desktop app yet. Add a public name with Let's Encrypt and try again." }) });
    renderWithProviders(<RemoteDesktopAppDialog device={DEV} onClose={vi.fn()} />);
    const dialog = await dialogFor();
    expect(await within(dialog).findByText(/no trusted web name/)).toBeInTheDocument();
    expect(saved).toHaveLength(0);
  });

  it("says the contract's sentence for an agent without the capability, and does not ask the server", async () => {
    const api = installDevice();
    const old = { ...DEV, agent: { ...AGENT, accepts: ["job.pwsh"] } };
    renderWithProviders(<RemoteDesktopAppDialog device={old} onClose={vi.fn()} />);
    const dialog = await dialogFor();
    expect(within(dialog).getByText(/agent is too old/)).toBeInTheDocument();
    expect(api.callsTo("GET /devices/d1/remote-desktop-app")).toHaveLength(0);
    expect(api.callsTo("POST /devices/d1/remote-desktop-app")).toHaveLength(0);
  });

  it("says plainly what to do when the step-up is not confirmed, and the server's own sentence for a refusal, with a button to try again", async () => {
    installDevice({ "POST /devices/d1/remote-desktop-app": fail(403, "step_up_required", "Step-up required.") });
    renderWithProviders(<RemoteDesktopAppDialog device={DEV} onClose={vi.fn()} />);
    // The provider registers the console's own step-up dialog when it mounts; this stands in for a person who gives up.
    setStepUpHandler(async () => false);
    const dialog = await dialogFor();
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
    renderWithProviders(<RemoteDesktopAppDialog device={DEV} onClose={vi.fn()} />);
    setStepUpHandler(asked);
    const dialog = await dialogFor();
    expect(await within(dialog).findByRole("region", { name: "The file was downloaded" })).toBeInTheDocument();
    expect(asked).toHaveBeenCalledTimes(1);
    expect(api.callsTo("POST /devices/d1/remote-desktop-app")).toHaveLength(2);
  });

  it("lists the device's native sessions and ends one: the owner's own, or any for a manager", async () => {
    const mk = (id: string, mine: boolean, operator: string) => ({ id, operator, mine, state: "open", front: "native", createdAt: "2026-12-06T09:00:00Z", openedAt: "2026-12-06T09:01:00Z", closedAt: null, closeReason: null, endsAt: "2026-12-06T17:00:00Z" });
    const items = [mk("s-mine", true, "alex@example.com"), mk("s-other", false, "bob@example.com"), { ...mk("s-done", false, "carol@example.com"), state: "closed", closeReason: "client_closed" }];
    const api = installDevice({ "GET /devices/d1/remote-desktop-app/sessions": ok({ items }), "DELETE /remote-desktop-app/sessions/:id": noContent }, ["device.remote_desktop"]);
    renderWithProviders(<RemoteDesktopAppDialog device={DEV} onClose={vi.fn()} />);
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
    renderWithProviders(<RemoteDesktopAppDialog device={DEV} onClose={vi.fn()} />);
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

  it("stays enabled while either way can open: the app does not need MeshAgent, the browser does not need the capability", () => {
    expect(remoteDesktopReason({ ...WIN, remoteAgent: false, remoteOnline: false, remote: null })).toBeNull();
    expect(remoteDesktopReason({ ...WIN, agent: { ...AGENT, accepts: [] }, remoteAgent: true, remoteOnline: true, remote: null })).toBeNull();
    expect(remoteDesktopReason({ ...WIN, online: false, agent: { ...AGENT, accepts: [] }, remoteAgent: true, remoteOnline: false, remote: null })).toBe("The device is offline.");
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
    expect(kindText({ kind: "console", front: "native" })).toBe("Hyper-V VM Console (.RDP File)");
    expect(kindText({ kind: "guest_rdp", front: "browser" })).toBe("Hyper-V Guest RDP");
    expect(kindText({ kind: "console" })).toBe("Hyper-V VM Console");
  });

  it("says where a session in the app connected from, and when that is not where the file was downloaded", () => {
    expect(fromText({})).toBe("");
    expect(fromText({ clientAddress: "203.0.113.9" })).toBe("from 203.0.113.9");
    expect(fromText({ clientAddress: "203.0.113.9", addressMismatch: true })).toBe("from 203.0.113.9 (not the address the file was downloaded from)");
  });

  it("says the time to use the file in whole minutes", () => {
    expect(withinText(120)).toBe("2 minutes");
    expect(withinText(45)).toBe("45 seconds");
  });
});
