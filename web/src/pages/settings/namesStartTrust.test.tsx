import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it } from "vitest";
import { baseRoutes, fail, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { renderApp } from "../../test/render";
import type { NamesStatus } from "./NamesPage";

const OLD = "https://rmm.example.net";
const NEW = "https://rmm.example.com";

const status: NamesStatus = {
  primary: { console: OLD },
  moves: [],
  generation: 0,
  addresses: [OLD, NEW],
  devices: { moved: 0, total: 1 },
  remote: { state: "idle" },
  removal: { state: "idle", reasons: [], devices: [], names: [] },
  redirect: { state: "idle", blockers: [] },
  failures: [],
  start: { blockers: [], devices: [], total: 0 },
  env: { state: "match", console: OLD, lines: [], servers: [] },
  serverId: "s1",
};

describe("Settings > Names > step 1, computers that would not trust the name", () => {
  it("shows the refusal with its list and then starts anyway", async () => {
    const user = userEvent.setup();
    let calls = 0;
    const server = installFakeApi({
      ...baseRoutes(sessionView({ globalPermissions: ["settings.manage"] })),
      ...unreportedRoutes(),
      "GET /settings/names": ok(status),
      "GET /settings/certificates": ok({ mode: "internal", managed: false, names: [], canAcme: true }),
      "POST /settings/names/move": () => {
        calls++;
        return calls === 1
          ? fail(409, "blocked", "The step is waiting: 1 computer would not trust rmm.example.com: pc-1 (its agent is on an IP address and cannot check a new name until it is updated).")
          : { status: 202, body: {} };
      },
    });
    renderApp("/settings?tab=names");
    const main = within(await screen.findByRole("main"));
    await user.type(await main.findByLabelText("Console address"), NEW);
    await user.click(main.getByRole("button", { name: "Move to…" }));
    await user.click(await screen.findByRole("button", { name: "Start the move" }));
    expect((await screen.findAllByText(/would not trust rmm.example.com: pc-1/)).length).toBeGreaterThan(0);

    await user.click(await main.findByRole("button", { name: "Start anyway…" }));
    await user.click(await screen.findByRole("button", { name: "Start the move" }));
    expect(server.call("POST /settings/names/move", 1).body).toEqual({ console: NEW, anyway: true });
  });
});
