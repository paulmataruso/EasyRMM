import { afterEach, describe, expect, it } from "vitest";
import { cleanup, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device, org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// A device's sections are a vertical column between the main sidebar and the page, not a bar across the page.

const SESSION = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "alert.view", "script.view", "log.view"] });
const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };

function serve() {
  const d = device("d1", "SRV-01", { platform: "linux", agent: AGENT });
  installFakeApi({
    ...baseRoutes(SESSION),
    ...unreportedRoutes(),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /devices/:id": () => ok(d),
    "GET /devices": () => ok({ items: [d] }),
    "GET /alerts/devices": ok({ items: [] }),
    "GET /audit": ok({ items: [] }),
    "GET /scripts": ok({ items: [] }),
    "GET /jobs": ok({ items: [] }),
    "GET /patching": ok({ configured: false }),
    "GET /devices/:id/agent-settings": ok({}),
    "GET /devices/:id/inventory/history": ok({ items: [] }),
  });
}

describe("the device section column", () => {
  afterEach(cleanup);

  it("is a vertical tablist outside the page content, with the hide rules of the old tabs", async () => {
    serve();
    renderApp("/devices/d1");
    const list = await screen.findByRole("tablist", { name: "SRV-01 sections" });
    expect(list).toHaveAttribute("aria-orientation", "vertical");
    expect(document.getElementById("main")?.contains(list)).toBe(false);
    expect(within(list).getByRole("tab", { name: "Overview" })).toHaveAttribute("aria-selected", "true");
    expect(within(list).getByRole("tab", { name: "Hardening" })).toBeInTheDocument();
    // Hidden by platform, permission or setup.
    expect(within(list).queryByRole("tab", { name: "Registry" })).not.toBeInTheDocument();
    expect(within(list).queryByRole("tab", { name: "Patches" })).not.toBeInTheDocument();
    expect(within(list).queryByRole("tab", { name: "Software" })).not.toBeInTheDocument();
  });

  it("follows the URL, and clicking a section changes it", async () => {
    const user = userEvent.setup();
    serve();
    renderApp("/devices/d1?tab=history");
    const list = await screen.findByRole("tablist", { name: "SRV-01 sections" });
    expect(within(list).getByRole("tab", { name: "History" })).toHaveAttribute("aria-selected", "true");
    await user.click(within(list).getByRole("tab", { name: "Overview" }));
    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent(/^\/devices\/d1$/));
    expect(within(list).getByRole("tab", { name: "Overview" })).toHaveAttribute("aria-selected", "true");
  });

  it("moves with Up, Down, Home and End", async () => {
    const user = userEvent.setup();
    serve();
    renderApp("/devices/d1");
    const list = await screen.findByRole("tablist", { name: "SRV-01 sections" });
    const tabs = within(list).getAllByRole("tab");
    tabs[0]?.focus();
    await user.keyboard("{ArrowDown}");
    await waitFor(() => expect(tabs[1]).toHaveAttribute("aria-selected", "true"));
    await user.keyboard("{End}");
    await waitFor(() => expect(tabs[tabs.length - 1]).toHaveAttribute("aria-selected", "true"));
    await user.keyboard("{ArrowDown}");
    await waitFor(() => expect(tabs[0]).toHaveAttribute("aria-selected", "true"));
    await user.keyboard("{ArrowUp}");
    await waitFor(() => expect(tabs[tabs.length - 1]).toHaveAttribute("aria-selected", "true"));
    await user.keyboard("{Home}");
    await waitFor(() => expect(tabs[0]).toHaveAttribute("aria-selected", "true"));
  });

  it("has a picker for small screens", async () => {
    const user = userEvent.setup();
    serve();
    renderApp("/devices/d1");
    const picker = await screen.findByRole("combobox", { name: /sections/ });
    await user.selectOptions(picker, "History");
    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("tab=history"));
  });

  it("is gone when no device is open", async () => {
    serve();
    renderApp("/devices");
    await screen.findByRole("heading", { name: "Devices", level: 1 });
    expect(screen.queryByRole("tablist", { name: /sections/ })).not.toBeInTheDocument();
  });
});
