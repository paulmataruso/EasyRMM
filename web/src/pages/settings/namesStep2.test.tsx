import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { renderApp } from "../../test/render";
import type { NamesStatus } from "./NamesPage";

// Step 2 of a move to a new name: remote access (ADR-0061, slice 5).

const SUPER = sessionView({ globalPermissions: ["settings.manage"] });
const OLD = "https://old.example.test";
const NEW = "https://rmm.example.test";

const status = (over: Partial<NamesStatus> = {}): NamesStatus => ({
  primary: { console: NEW, mesh: "https://mesh.rmm.example.test" },
  moves: [
    {
      id: "m1",
      generation: 1,
      from: { console: OLD },
      to: { console: NEW, mesh: "https://mesh.rmm.example.test" },
      startedAt: "2026-12-03T10:00:00Z",
      via: "console",
    },
  ],
  generation: 1,
  addresses: [OLD, NEW],
  devices: { moved: 3, total: 4 },
  remote: { state: "ready", name: "https://mesh.rmm.example.test" },
  removal: { state: "idle", reasons: [], devices: [], names: [] },
  start: { blockers: [], devices: [], total: 0 },
  env: { state: "match", console: "https://rmm.example.test", lines: [], servers: [] },
  serverId: "s1",
  redirect: { state: "ready", blockers: ["single sign-on through Entra has not completed a sign-in at rmm.example.test"] },
  failures: [{ deviceId: "d1", name: "front-desk", error: "the name does not resolve", at: "2026-12-03T10:05:00Z" }],
  ...over,
});

const routes = (s: NamesStatus, extra: Record<string, unknown> = {}) => ({
  ...baseRoutes(SUPER),
  ...unreportedRoutes(),
  "GET /settings/names": ok(s),
  "GET /settings/certificates": ok({ mode: "internal", managed: false, names: [], canAcme: true }),
  ...extra,
});

describe("Settings > Names > step 2", () => {
  it("moves remote access after a confirmation, and lists the computers that could not move", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(status(), { "POST /settings/names/remote": { status: 202, body: {} } }));
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByTestId("remote-summary")).toHaveTextContent("Remote access will move to https://mesh.rmm.example.test.");
    expect(main.getByTestId("move-failures")).toHaveTextContent("front-desk: the name does not resolve");

    await user.click(main.getByRole("button", { name: /Move remote access/ }));
    expect(await screen.findByText(/ends every open remote session/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Move remote access" }));
    expect(server.call("POST /settings/names/remote").body).toEqual({ confirm: true });
  });

  it("waits when remote access moved a moment ago, and shows where it is once moved", async () => {
    installFakeApi(routes(status({ remote: { state: "ready", name: "https://mesh.rmm.example.test", waitUntil: "2026-12-03T10:15:00Z" }, failures: [] })));
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText(/Wait until/)).toBeInTheDocument();
    expect(main.getByRole("button", { name: /Move remote access/ })).toBeDisabled();
  });

  it("offers nothing without remote access or without a move", async () => {
    installFakeApi(routes(status({ remote: { state: "off" }, failures: [] })));
    const { unmount } = renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByTestId("remote-summary")).toHaveTextContent("not turned on");
    expect(main.queryByRole("button", { name: /Move remote access/ })).toBeNull();
    unmount();

    installFakeApi(routes(status({ remote: { state: "done", name: "https://mesh.rmm.example.test", movedAt: "2026-12-03T11:00:00Z" }, failures: [] })));
    renderApp("/settings?tab=names");
    const again = within(await screen.findByRole("main"));
    expect(await again.findByTestId("remote-summary")).toHaveTextContent("Remote access is on https://mesh.rmm.example.test.");
    expect(again.queryByRole("button", { name: /Move remote access/ })).toBeNull();
  });
});

describe("Settings > Names > step 4", () => {
  it("waits for a provider, and redirects anyway after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(status({ failures: [] }), { "POST /settings/names/redirect": { status: 202, body: {} } }));
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByTestId("redirect-blockers")).toHaveTextContent("single sign-on through Entra");
    await user.click(main.getByRole("button", { name: /Redirect anyway/ }));
    await user.click(await screen.findByRole("button", { name: "Redirect anyway" }));
    expect(server.call("POST /settings/names/redirect").body).toEqual({ anyway: true });
  });

  it("redirects without the override when nothing is waited for", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(status({ failures: [], redirect: { state: "ready", blockers: [] } }), { "POST /settings/names/redirect": { status: 202, body: {} } }),
    );
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    await user.click(await main.findByRole("button", { name: /Redirect browsers/ }));
    await user.click(await screen.findByRole("button", { name: "Redirect browsers" }));
    expect(server.call("POST /settings/names/redirect").body).toEqual({ anyway: false });
  });
});

describe("Settings > Names > step 5", () => {
  const ready = (over: Partial<NamesStatus["removal"]> = {}) =>
    status({
      failures: [],
      redirect: { state: "done", blockers: [], redirectAt: "2026-12-03T11:00:00Z" },
      removal: { state: "ready", reasons: [], devices: [], names: [OLD], ...over },
    });

  it("removes the old name after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(ready(), { "POST /settings/names/remove": { status: 202, body: {} } }));
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByTestId("removal-summary")).toHaveTextContent(`${OLD} will stop being served.`);
    await user.click(main.getByRole("button", { name: /Remove the old name/ }));
    await user.click(await screen.findByRole("button", { name: "Remove the old name" }));
    expect(server.call("POST /settings/names/remove").body).toEqual({ anyway: false });
  });

  it("lists what it waits for, and removes anyway", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(
        ready({
          reasons: ["1 agent seen in the last 30 days is still on an old name"],
          devices: [{ deviceId: "d9", name: "front-desk", agent: "easypatch", seenAt: "2026-12-02T10:00:00Z" }],
        }),
        { "POST /settings/names/remove": { status: 202, body: {} } },
      ),
    );
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByTestId("removal-reasons")).toHaveTextContent("still on an old name");
    expect(main.getByTestId("removal-devices")).toHaveTextContent("front-desk: the EasyPatch agent is on an old name");
    expect(main.getByTestId("removal-installs")).toHaveTextContent("stop working at this step");
    expect(main.getByRole("link", { name: "Add devices" })).toHaveAttribute("href", "/devices/add");
    await user.click(main.getByRole("button", { name: /Remove anyway/ }));
    await user.click(await screen.findByRole("button", { name: "Remove anyway" }));
    expect(server.call("POST /settings/names/remove").body).toEqual({ anyway: true });
  });

  it("shows the move finished", async () => {
    installFakeApi(routes(ready({ state: "done", removedAt: "2026-12-03T12:00:00Z" })));
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByTestId("removal-summary")).toHaveTextContent("no longer served");
    expect(main.queryByRole("button", { name: /Remove/ })).toBeNull();
  });
});
