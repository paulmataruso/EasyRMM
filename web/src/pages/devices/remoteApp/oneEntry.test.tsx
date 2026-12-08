import { afterEach, describe, expect, it } from "vitest";
import { cleanup, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { REMOTE_KIND_NAMES } from "../../../components/StatusBadges";
import { QuickConnectPanel } from "../../../nav/QuickConnect";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../../test/fakeApi";
import { device } from "../../../test/fixtures";
import { renderWithProviders } from "../../../test/render";
import { allowedKinds } from "../remote";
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
    expect(ENTRY).toBe("Remote Desktop");
    expect(Object.values(REMOTE_KIND_NAMES).filter((n) => n === ENTRY)).toHaveLength(1);
  });
});

describe("the entry in each menu", () => {
  afterEach(cleanup);
  const WIN = device("d1", "FRONT-DESK", { platform: "windows", online: true });

  function api() {
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: true })),
      "GET /devices/d1/remote-desktop-app": ok({ available: true }),
      "GET /devices/d1/remote-desktop-app/sessions": ok({ items: [] }),
    });
  }

  it("is one button in the device page's header, and it opens the dialog", async () => {
    api();
    renderWithProviders(<RemoteDesktopButton device={WIN} primary />);
    const buttons = screen.getAllByRole("button", { name: ENTRY });
    expect(buttons).toHaveLength(1);
    await userEvent.click(buttons[0]!);
    expect(await screen.findByRole("dialog", { name: /Remote Desktop on FRONT-DESK/ })).toBeInTheDocument();
  });

  it("is one button in Quick connect, and it opens the same dialog", async () => {
    api();
    const anchor = document.createElement("button");
    document.body.appendChild(anchor);
    renderWithProviders(<QuickConnectPanel device={WIN} anchor={anchor} onClose={() => undefined} />);
    const list = screen.getByRole("list", { name: "Open a session" });
    const buttons = within(list).getAllByRole("button", { name: ENTRY });
    expect(buttons).toHaveLength(1);
    await userEvent.click(buttons[0]!);
    expect(await screen.findByRole("dialog", { name: /Remote Desktop on FRONT-DESK/ })).toBeInTheDocument();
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
