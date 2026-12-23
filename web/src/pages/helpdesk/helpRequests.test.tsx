import { afterEach, describe, expect, it, vi } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import type { HelpRequestDetail } from "./types";

// Get help (ADR-0121): the queue, one request, Connect and the settings.

const request: HelpRequestDetail = {
  id: "h1", reference: "H-1", organizationId: "o1", organizationName: "Northwind", siteId: "s1", siteName: "Office",
  deviceId: "d1", deviceName: "FRONT-PC", user: "NW\\anna", text: "The printer says <b>offline</b>\nsince lunch", state: "open",
  assigneeId: null, assigneeName: "", closingMessage: "", createdAt: "2026-12-23T10:00:00Z", closedAt: null, screenshots: 1,
  canManage: true, canSeeScreen: true,
  events: [{ at: "2026-12-23T10:00:00Z", actor: "NW\\anna", kind: "created", note: "" }],
  shots: [{ id: "p1", width: 800, height: 600 }],
  connect: null,
};

const session = () => sessionView({ permissions: ["org.view", "org.manage", "site.view", "site.manage", "device.view", "alert.view", "alert.manage", "device.remote_desktop"] });

function routes(detail: () => HelpRequestDetail) {
  return {
    ...baseRoutes(session()),
    ...unreportedRoutes(),
    "GET /organizations": ok({ items: [org("o1", "Northwind")] }),
    "GET /help-requests": () => ok({ items: [detail()] }),
    "GET /help-requests/:id": () => ok(detail()),
    "POST /help-requests/:id/take": () => ok(detail()),
    "POST /help-requests/:id/close": () => ok(detail()),
    "POST /help-requests/:id/notes": () => ok(detail()),
    "DELETE /help-requests/:id/screenshots": () => ok({ ...detail(), shots: [] }),
  };
}

const connect = (status: NonNullable<HelpRequestDetail["connect"]>["status"]) => ({ id: "c1", technician: "Alex", status, expiresAt: "2030-01-01T00:00:00Z" });

function popupStub() {
  const popup = {
    closed: false, focus: vi.fn(), close: vi.fn(), document: { title: "", body: { textContent: "" } },
    location: { pathname: "blank", search: "", hash: "", assign: vi.fn() },
  };
  vi.stubGlobal("open", vi.fn(() => popup));
  return popup;
}

afterEach(() => vi.unstubAllGlobals());

describe("Help requests", () => {
  it("lists them, and shows the words as text with no screenshot fetched until asked", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(() => request));
    // Added last: the route for one request would take "count" for an ID.
    server.on("GET /help-requests/count", ok({ open: 1 }));
    renderApp("/help-requests");
    await user.click(await screen.findByRole("button", { name: /H-1/ }));
    const card = await screen.findByRole("dialog");
    expect(await within(card).findByText(/since lunch/)).toHaveTextContent("<b>offline</b>");
    expect(within(card).queryByRole("img")).toBeNull();
    await user.click(within(card).getByRole("button", { name: "Show screenshot 1" }));
    expect(within(card).getByRole("img", { name: "Screenshot 1 of 1" })).toHaveAttribute("src", "/api/v1/help-requests/h1/screenshots/p1");
    await waitFor(() => expect(document.title).toBe("(1) Help requests · EasyRMM"));

    await user.click(within(card).getByRole("button", { name: "Take" }));
    await user.type(within(card).getByLabelText("Note"), "Ordered toner");
    await user.click(within(card).getByRole("button", { name: "Add note" }));
    await waitFor(() => expect(server.call("POST /help-requests/:id/notes").body).toEqual({ note: "Ordered toner" }));
    expect(server.callsTo("POST /help-requests/:id/take")).toHaveLength(1);

    await user.click(within(card).getByRole("button", { name: "Close request" }));
    await user.type(screen.getByLabelText("Message to the person (optional)"), "Fixed.");
    await user.click(screen.getAllByRole("button", { name: "Close request" }).at(-1)!);
    await waitFor(() => expect(server.call("POST /help-requests/:id/close").body).toEqual({ message: "Fixed." }));

    await user.click(within(card).getByRole("button", { name: "Delete screenshots" }));
    await user.click(screen.getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(server.callsTo("DELETE /help-requests/:id/screenshots")).toHaveLength(1));
  });

  it("offers no screenshot or Connect without remote desktop", async () => {
    installFakeApi(routes(() => ({ ...request, canSeeScreen: false })));
    renderApp("/help-requests?request=h1");
    const card = await screen.findByRole("dialog");
    expect(await within(card).findByText(/needs permission/)).toBeInTheDocument();
    expect(within(card).queryByRole("button", { name: "Connect" })).toBeNull();
  });

  it("opens the remote desktop in the window made on the click once the person allows", async () => {
    const user = userEvent.setup();
    const popup = popupStub();
    let current = request;
    const server = installFakeApi(routes(() => current));
    server.on("POST /help-requests/:id/connect", () => {
      current = { ...request, connect: connect("waiting") };
      return ok(current);
    });
    renderApp("/help-requests?request=h1");
    await user.click(await screen.findByRole("button", { name: "Connect" }));
    expect(await screen.findByText(/to choose Allow or Not now/)).toBeInTheDocument();
    expect(popup.location.assign).not.toHaveBeenCalled();
    current = { ...request, connect: connect("allow") };
    await waitFor(() => expect(popup.location.assign).toHaveBeenCalledWith("/devices/d1/remote/desktop"), { timeout: 4000 });
  });

  it("closes the waiting window on Not now", async () => {
    const user = userEvent.setup();
    const popup = popupStub();
    // Each test's computer is its own: a session window is kept by computer.
    let current = { ...request, deviceId: "d2" };
    const server = installFakeApi(routes(() => current));
    server.on("POST /help-requests/:id/connect", () => {
      current = { ...current, connect: connect("refuse") };
      return ok(current);
    });
    renderApp("/help-requests?request=h1");
    await user.click(await screen.findByRole("button", { name: "Connect" }));
    expect(await screen.findByText(/answered Not now/)).toBeInTheDocument();
    await waitFor(() => expect(popup.close).toHaveBeenCalled());
    expect(popup.location.assign).not.toHaveBeenCalled();
  });

  it("offers to connect without asking only when no answer came, and records it", async () => {
    const user = userEvent.setup();
    popupStub();
    const server = installFakeApi(routes(() => ({ ...request, deviceId: "d3", connect: connect("timeout") })));
    server.on("POST /help-requests/:id/connect/unasked", ok(request));
    renderApp("/help-requests?request=h1");
    await user.click(await screen.findByRole("button", { name: "Connect without asking" }));
    await waitFor(() => expect(server.callsTo("POST /help-requests/:id/connect/unasked")).toHaveLength(1));
    expect(window.open).toHaveBeenCalled();
  });

  it("turns Get help on for an organization and shows which computers can", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(() => request),
      "GET /organizations/:id": ok(org("o1", "Northwind")),
      "GET /organizations/:id/help-settings": ok({ enabled: false, label: "", includeServers: false, screenshotDays: 30, devices: { ready: 3, unavailable: 2, unsupported: 1 } }),
      "PUT /organizations/:id/help-settings": ok({}),
    });
    const { HelpSettingsCard } = await import("./HelpSettingsCard");
    const { renderWithProviders } = await import("../../test/render");
    renderWithProviders(<HelpSettingsCard organizationId="o1" />);
    await user.click(await screen.findByLabelText("Show the button on this organization's computers"));
    expect(screen.getByText(/3 Windows computers can show it/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Save Get help" }));
    await waitFor(() =>
      expect(server.call("PUT /organizations/:id/help-settings").body).toEqual({ enabled: true, label: "", includeServers: false, screenshotDays: 30 }),
    );
  });

  it("sets a site's own answer", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(session()),
      "GET /sites/:id/help-settings": ok({ mode: "inherit", label: "", effective: false }),
      "PUT /sites/:id/help-settings": ok({}),
    });
    const { SiteHelpSettingsCard } = await import("./HelpSettingsCard");
    const { renderWithProviders } = await import("../../test/render");
    renderWithProviders(<SiteHelpSettingsCard siteId="s1" />);
    await user.selectOptions(await screen.findByLabelText("At this site"), "on");
    await user.click(screen.getByRole("button", { name: "Save Get help" }));
    await waitFor(() => expect(server.call("PUT /sites/:id/help-settings").body).toEqual({ mode: "on", label: "" }));
  });
});
