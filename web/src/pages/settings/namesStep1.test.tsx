import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it } from "vitest";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { renderApp } from "../../test/render";
import type { NamesStatus } from "./NamesPage";

const SUPER = sessionView({ globalPermissions: ["settings.manage"] });

const OLD = "https://rmm.example.net";
const NEW = "https://rmm.example.com";

const status = (over: Partial<NamesStatus> = {}): NamesStatus => ({
  primary: { console: OLD },
  moves: [],
  generation: 0,
  addresses: [OLD, NEW],
  devices: { moved: 0, total: 3 },
  remote: { state: "idle" },
  removal: { state: "idle", reasons: [], devices: [], names: [] },
  redirect: { state: "idle", blockers: [] },
  failures: [],
  start: { blockers: [], devices: [], total: 0 },
  env: { state: "match", console: OLD, lines: [], servers: [] },
  serverId: "s1",
  ...over,
});

const routes = (s: NamesStatus, extra: Record<string, unknown> = {}) => ({
  ...baseRoutes(SUPER),
  ...unreportedRoutes(),
  "GET /settings/names": ok(s),
  "GET /settings/certificates": ok({ mode: "internal", managed: false, names: [], canAcme: true }),
  ...extra,
});

describe("Settings > Names > step 1", () => {
  it("lists the computers that cannot follow, updates them, and starts anyway", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(
        status({
          start: {
            blockers: ["2 computers seen in the last 30 days have an agent that cannot follow a move yet"],
            devices: [
              { deviceId: "d1", name: "front-desk", seenAt: "2026-12-03T09:00:00Z" },
              { deviceId: "d2", name: "till-2", seenAt: "2026-12-03T09:00:00Z" },
            ],
            total: 2,
          },
        }),
        { "POST /settings/names/update-agents": { status: 202, body: { asked: 2 } }, "POST /settings/names/move": { status: 202, body: {} } },
      ),
    );
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByTestId("start-blockers")).toHaveTextContent("cannot follow a move");
    expect(main.getByTestId("start-devices")).toHaveTextContent("front-desk");

    await user.click(main.getByRole("button", { name: "Update these agents" }));
    expect(server.call("POST /settings/names/update-agents")).toBeTruthy();

    await user.type(main.getByLabelText("Console address"), NEW);
    await user.click(main.getByRole("button", { name: /Start anyway/ }));
    await user.click(await screen.findByRole("button", { name: "Start the move" }));
    expect(server.call("POST /settings/names/move").body).toEqual({ console: NEW, anyway: true });
  });

  it("shows the lines to write after a move, and offers a move to a pair in .env that nothing explains", async () => {
    installFakeApi(
      routes(
        status({
          primary: { console: NEW },
          moves: [{ id: "m1", generation: 1, from: { console: OLD }, to: { console: NEW }, startedAt: "2026-12-03T10:00:00Z", via: "console" }],
          env: { state: "write", console: OLD, lines: [`EASYRMM_PUBLIC_URL=${NEW}`], servers: [] },
        }),
      ),
    );
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByTestId("env-lines")).toHaveTextContent(`EASYRMM_PUBLIC_URL=${NEW}`);
    expect(main.queryByRole("button", { name: /names in .env/ })).toBeNull();
  });

  it("offers the move to .env, and forgets a server that is gone", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(
        status({
          env: {
            state: "offer",
            console: NEW,
            lines: [],
            servers: [
              { id: "s1", console: NEW, seenAt: "2026-12-03T10:00:00Z", stale: false },
              { id: "s2", console: OLD, seenAt: "2026-10-01T10:00:00Z", stale: true },
            ],
          },
        }),
        { "POST /settings/names/move-to-env": { status: 202, body: {} }, "POST /settings/names/forget-server": { status: 204, body: null } },
      ),
    );
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByTestId("env-offer")).toHaveTextContent(`names ${NEW}`);
    await user.click(main.getByRole("button", { name: "Forget" }));
    expect(server.call("POST /settings/names/forget-server").body).toEqual({ id: "s2" });
    await user.click(main.getByRole("button", { name: /Move to the names in .env/ }));
    await user.click(await screen.findByRole("button", { name: "Start the move" }));
    expect(server.call("POST /settings/names/move-to-env").body).toEqual({ anyway: false });
  });
});
