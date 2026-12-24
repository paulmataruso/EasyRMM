import { afterEach, describe, expect, it, vi } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { REMOTE_KIND_NAMES } from "../../components/StatusBadges";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// The four remote buttons of a device offer the same ways to open, in the same order.

const ADMIN = sessionView({ isSuperAdmin: true });
const WIN = device("d1", "FRONT-DESK", { platform: "windows", online: true, remoteAgent: true, remoteOnline: true });
const KINDS = ["desktop", "rdp", "terminal", "files"] as const;

async function openMenu(kind: (typeof KINDS)[number]) {
  const user = userEvent.setup();
  installFakeApi({ ...baseRoutes(ADMIN), ...unreportedRoutes(), "GET /devices/:id": ok(WIN), "GET /audit": ok({ items: [] }) });
  renderApp("/devices/d1");
  await user.click(await screen.findByRole("button", { name: `Open ${REMOTE_KIND_NAMES[kind]}: other ways` }));
  return { user, menu: screen.getByRole("menu", { name: `Open ${REMOTE_KIND_NAMES[kind]}` }) };
}

describe.each(KINDS)("the %s button's menu", (kind) => {
  afterEach(() => vi.unstubAllGlobals());

  it("lists a new window, a new tab and this tab, in that order", async () => {
    const { menu } = await openMenu(kind);
    expect(within(menu).getAllByRole("menuitem").map((i) => i.textContent)).toEqual(["Open in a new window", "Open in a new tab", "Open in this tab"]);
    expect(within(menu).getByRole("menuitem", { name: "Open in this tab" })).toHaveAttribute("href", `/devices/d1/remote/${kind}`);
  });

  it("opens a new tab with no window features and no opener", async () => {
    const tab = { opener: window as unknown };
    const open = vi.fn<typeof window.open>(() => tab as unknown as Window);
    vi.stubGlobal("open", open);
    const { user, menu } = await openMenu(kind);
    await user.click(within(menu).getByRole("menuitem", { name: "Open in a new tab" }));
    expect(open.mock.calls).toEqual([[`/devices/d1/remote/${kind}`, "_blank"]]);
    expect(tab.opener).toBeNull();
    expect(screen.queryByText(/Your browser blocked/)).not.toBeInTheDocument();
  });

  it("says so when the browser blocks the tab", async () => {
    vi.stubGlobal("open", vi.fn(() => null));
    const { user, menu } = await openMenu(kind);
    await user.click(within(menu).getByRole("menuitem", { name: "Open in a new tab" }));
    expect(await screen.findByText(/Your browser blocked the new tab/)).toBeInTheDocument();
  });
});

describe("the remote buttons on a very narrow page", () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it("are icons named in full, with their arrows", async () => {
    // jsdom has no layout: every form of the header is wider than the page.
    vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(300);
    vi.spyOn(HTMLElement.prototype, "offsetWidth", "get").mockReturnValue(1000);
    installFakeApi({ ...baseRoutes(ADMIN), ...unreportedRoutes(), "GET /devices/:id": ok(WIN), "GET /audit": ok({ items: [] }) });
    renderApp("/devices/d1");
    for (const kind of KINDS) {
      const name = `Open ${REMOTE_KIND_NAMES[kind]}`;
      const main = await screen.findByRole("button", { name });
      expect(main).toHaveAttribute("title", name);
      expect(main).toHaveTextContent("");
      expect(screen.getByRole("button", { name: `${name}: other ways` })).toBeInTheDocument();
    }
  });
});
