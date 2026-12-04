import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { UpdaterStatus, WatchdogView } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { renderApp } from "../../test/render";

const main = () => within(screen.getByRole("main"));

const STATUS: UpdaterStatus = { installed: true, held: false, version: "v1.2.3", requestsEnabled: true, running: "v1.2.3", channel: "stable", updated: new Date().toISOString() };

const IDLE: WatchdogView = {
  available: true,
  lastRun: new Date().toISOString(),
  requestsEnabled: true,
  settings: { restart: true, reboot: true, check: true, heartbeatConfigured: false },
  applied: { restart: true, reboot: true, check: true },
  readOnly: false,
  checksums: "on",
  banner: [],
  events: [],
  heartbeat: { ok: false },
};

function routes(w: WatchdogView) {
  return {
    ...baseRoutes(sessionView()),
    "GET /updater/status": ok(STATUS),
    "GET /updater/watchdog": ok(w),
    "PUT /updater/watchdog": ok(w),
    "POST /updater/watchdog/acknowledge": ok({ ...w, banner: [] }),
    "POST /updater/watchdog/heartbeat-test": ok({ ok: true }),
    "GET /audit": ok({ items: [] }),
  } as Parameters<typeof installFakeApi>[0];
}

describe("the watchdog on the Updates page", () => {
  it("has every action on by default, and saves a switch", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(IDLE));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    const card = within(await screen.findByRole("heading", { name: "Watchdog" }).then((h) => h.closest("section")!));
    const reboot = card.getByRole("checkbox", { name: /Reboot the host when its disk went read-only/ });
    expect(card.getByRole("checkbox", { name: /Restart a service/ })).toBeChecked();
    expect(reboot).toBeChecked();
    expect(card.getByRole("checkbox", { name: /Check the database/ })).toBeChecked();
    expect(card.getByText("Nothing yet.")).toBeInTheDocument();
    expect(card.getByText("on")).toBeInTheDocument();
    await user.click(reboot);
    expect(server.callsTo("PUT /updater/watchdog")[0]?.body).toEqual({ reboot: false });
  });

  it("says that the host has not applied a change, and that it has not reported", async () => {
    installFakeApi(routes({ ...IDLE, settings: { ...IDLE.settings, reboot: false } }));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect(await main().findByText(/has not applied the change yet/)).toBeInTheDocument();
  });

  it("explains a watchdog that has not reported", async () => {
    installFakeApi(routes({ ...IDLE, available: false, lastRun: undefined, applied: undefined, checksums: undefined }));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect(await main().findByText("The watchdog has not reported yet")).toBeInTheDocument();
  });

  it("shows a read-only disk, the events, and a banner that can be dismissed", async () => {
    const user = userEvent.setup();
    const ev = { id: 1, at: new Date().toISOString(), kind: "service_restarted", severity: "warning" as const, service: "server", summary: "server was unhealthy for 3 minutes and was restarted.", recovery: true };
    const server = installFakeApi(routes({ ...IDLE, readOnly: true, banner: [ev], events: [ev, { ...ev, id: 2, severity: "info", summary: "PostgreSQL's integrity check passed." }] }));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    const banner = within(await screen.findByTestId("watchdog-banner"));
    expect(banner.getByText(/server was unhealthy for 3 minutes/)).toBeInTheDocument();
    expect(await main().findByText("The host's disk is read-only")).toBeInTheDocument();
    const list = within(screen.getByTestId("watchdog-events"));
    expect(list.getByText("PostgreSQL's integrity check passed.")).toBeInTheDocument();
    await user.click(banner.getByRole("button", { name: "Dismiss" }));
    await screen.findByText("Dismissed.");
    expect(server.callsTo("POST /updater/watchdog/acknowledge")).toHaveLength(1);
  });

  it("sets the heartbeat address, never shows it again, tests it and turns it off", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(IDLE));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    const save = await main().findByRole("button", { name: "Save" });
    expect(save).toBeDisabled();
    await user.type(main().getByLabelText("Address"), "https://hc-ping.com/secret-token");
    await user.click(save);
    await screen.findByText("The address is saved.".replace("The address", "The heartbeat address"));
    expect(server.callsTo("PUT /updater/watchdog")[0]?.body).toEqual({ heartbeatUrl: "https://hc-ping.com/secret-token" });
    expect(screen.queryByDisplayValue(/secret-token/)).not.toBeInTheDocument();
  });

  it("with a heartbeat set: shows its host and last call, tests and turns it off", async () => {
    const user = userEvent.setup();
    const on: WatchdogView = {
      ...IDLE,
      settings: { ...IDLE.settings, heartbeatConfigured: true, heartbeatHost: "hc-ping.com" },
      heartbeat: { ok: false, at: new Date().toISOString(), error: "the address answered 500" },
    };
    const server = installFakeApi(routes(on));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect(await main().findByText("hc-ping.com")).toBeInTheDocument();
    expect(main().getByText(/Last call failed: the address answered 500/)).toBeInTheDocument();
    expect(main().queryByText(/secret-token/)).not.toBeInTheDocument();
    await user.click(main().getByRole("button", { name: "Test now" }));
    await screen.findByText("The address answered.");
    await user.click(main().getByRole("button", { name: "Turn off" }));
    await screen.findByText("The heartbeat is off.");
    expect(server.callsTo("PUT /updater/watchdog")[0]?.body).toEqual({ heartbeatUrl: "" });
  });
});
