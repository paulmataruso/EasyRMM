import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { REMOTE_KIND_NAMES } from "../../../components/StatusBadges";
import { QuickConnectPanel } from "../../../nav/QuickConnect";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../../test/fakeApi";
import { device } from "../../../test/fixtures";
import { renderWithProviders } from "../../../test/render";
import { allowedKinds } from "../remote";
import { CAPABILITY_RDP_RELAY } from "../modules/hyperv/access/native.gen";
import { offersRemoteDesktop, RemoteDesktopButton } from "./RemoteDesktopDialog";

// The registry of the one "Remote Desktop" entry (ADR-0107, G7): every place that lists a device's remote session kinds takes them
// from allowedKinds, and the Remote Desktop entry is in that list once, for the same devices, under one name, opening one dialog.

const ENTRY = REMOTE_KIND_NAMES.rdp;

describe("the registry of session kinds", () => {
  it("lists the Remote Desktop entry once, for exactly the Windows devices that may open a remote desktop", () => {
    for (const platform of ["windows", "linux", "macos"] as const) {
      for (const bits of Array.from({ length: 8 }, (_, i) => i)) {
        const d = { platform, canDesktop: Boolean(bits & 1), canTerminal: Boolean(bits & 2), canFiles: Boolean(bits & 4) };
        const kinds = allowedKinds(d);
        expect(kinds.filter((k) => k === "rdp").length).toBeLessThanOrEqual(1);
        expect(kinds.includes("rdp")).toBe(d.canDesktop && platform === "windows");
        expect(offersRemoteDesktop(d)).toBe(kinds.includes("rdp"));
        expect(new Set(kinds).size).toBe(kinds.length);
      }
    }
  });

  it("gives the entry one name that no other kind shares", () => {
    expect(ENTRY).toBe("RDP");
    expect(Object.values(REMOTE_KIND_NAMES).filter((n) => n === ENTRY)).toHaveLength(1);
  });
});

describe("the entry in each menu", () => {
  afterEach(cleanup);
  const AGENT = { version: "1.0.0-rc.35", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-06T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, powerShell7: null };
  const WIN = device("d1", "FRONT-DESK", { platform: "windows", online: true, remoteAgent: true, remoteOnline: true, agent: { ...AGENT, accepts: [CAPABILITY_RDP_RELAY] } });

  function api() {
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: true })),
      "GET /devices/d1/remote-desktop-app": ok({ available: true }),
      "GET /devices/d1/remote-desktop-app/sessions": ok({ items: [] }),
      "POST /devices/d1/remote-desktop-app": ok({ sessionId: "s", rdpFile: btoa("x"), fileName: "x.rdp", label: "x", expiresAt: new Date(Date.now() + 120_000).toISOString(), endsAt: "2026-12-06T18:00:00Z" }),
    });
  }

  let opened: string[];
  beforeEach(() => {
    opened = [];
    vi.spyOn(window, "open").mockImplementation((url?: string | URL) => {
      opened.push(String(url));
      return { focus: vi.fn(), closed: true, location: { pathname: "", search: "", hash: "", assign: vi.fn() } } as unknown as Window;
    });
  });
  afterEach(() => vi.restoreAllMocks());

  it("is one button in the device page's header: one click opens the session in a new window, with no dialog", async () => {
    api();
    renderWithProviders(<RemoteDesktopButton device={WIN} primary />);
    const buttons = screen.getAllByRole("button", { name: ENTRY });
    expect(buttons).toHaveLength(1);
    await userEvent.click(buttons[0]!);
    expect(opened).toEqual(["/devices/d1/remote/rdp"]);
    expect(screen.queryByRole("dialog")).toBeNull();
  });

  it("holds the other ways in the arrow beside it: this tab, and the Remote Desktop app, which opens its own dialog", async () => {
    api();
    renderWithProviders(<RemoteDesktopButton device={WIN} primary />);
    await userEvent.click(screen.getByRole("button", { name: "Open RDP: other ways" }));
    const menu = screen.getByRole("menu", { name: "Open RDP" });
    expect(within(menu).getAllByRole("menuitem").map((i) => i.textContent)).toEqual(["Open in a new window", "Open in a new tab", "Open in this tab", "Open in Remote Desktop app"]);
    expect(within(menu).getByRole("menuitem", { name: "Open in this tab" })).toHaveAttribute("href", "/devices/d1/remote/rdp");
    await userEvent.click(within(menu).getByRole("menuitem", { name: "Open in Remote Desktop app" }));
    expect(await screen.findByRole("dialog", { name: /Remote Desktop app: FRONT-DESK/ })).toBeInTheDocument();
    expect(opened).toEqual([]);
  });

  it("offers no app item for an agent that cannot relay it, and the main button still opens the window", async () => {
    api();
    const old = { ...WIN, agent: { ...WIN.agent!, accepts: [] } };
    renderWithProviders(<RemoteDesktopButton device={old} primary />);
    await userEvent.click(screen.getByRole("button", { name: "Open RDP: other ways" }));
    expect(within(screen.getByRole("menu")).getAllByRole("menuitem").map((i) => i.textContent)).toEqual(["Open in a new window", "Open in a new tab", "Open in this tab"]);
  });

  it("is one button in Quick connect that opens the window, with the tab and the app beside it", async () => {
    api();
    const anchor = document.createElement("button");
    document.body.appendChild(anchor);
    renderWithProviders(<QuickConnectPanel device={WIN} anchor={anchor} onClose={() => undefined} />);
    const list = screen.getByRole("list", { name: "Open a session" });
    const buttons = within(list).getAllByRole("button", { name: ENTRY });
    expect(buttons).toHaveLength(1);
    await userEvent.click(buttons[0]!);
    expect(opened).toEqual(["/devices/d1/remote/rdp"]);
    expect(screen.queryByRole("dialog", { name: /Remote Desktop app/ })).toBeNull();
    anchor.remove();
  });

  it("opens the app's dialog from Quick connect's own button", async () => {
    api();
    const anchor = document.createElement("button");
    document.body.appendChild(anchor);
    renderWithProviders(<QuickConnectPanel device={WIN} anchor={anchor} onClose={() => undefined} />);
    expect(screen.getByRole("link", { name: "Open RDP in this tab" })).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Open RDP in the Remote Desktop app" }));
    expect(await screen.findByRole("dialog", { name: /Remote Desktop app: FRONT-DESK/ })).toBeInTheDocument();
    anchor.remove();
  });

  it("is not in a menu for a device that may not open a remote desktop", () => {
    api();
    const linux = device("d2", "BUILD-1", { platform: "linux", online: true });
    const anchor = document.createElement("button");
    document.body.appendChild(anchor);
    renderWithProviders(<QuickConnectPanel device={linux} anchor={anchor} onClose={() => undefined} />);
    expect(screen.queryByRole("button", { name: ENTRY })).not.toBeInTheDocument();
    anchor.remove();
  });
});
