import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { AuthorityStatus, JobKeyStatus } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { renderApp } from "../../test/render";

// Replacing the certificate authority from Settings > Job key (ADR-0057, "Amended 2026-12-03").

const QUIET: JobKeyStatus = {
  floor: 1,
  keys: [{ generation: 1, fingerprint: "1a2b 3c4d", reason: "initial", createdAt: "2026-10-01T09:00:00Z", held: true }],
  servers: [],
};
const NONE: AuthorityStatus = {
  phase: "none",
  agents: { oldOnly: 0, both: 0, newOnly: 0, notReporting: 0, other: 0 },
  total: 0,
  restartPending: false,
  patch: { old: 0, new: 0, other: 0 },
};
const BEHIND: AuthorityStatus = {
  phase: "both",
  beganAt: "2026-12-03T09:00:00Z",
  old: "aaaaaaaaaaaaaaaaaaaaaaaa",
  new: "bbbbbbbbbbbbbbbbbbbbbbbb",
  agents: { oldOnly: 2, both: 5, newOnly: 0, notReporting: 1, other: 0 },
  total: 8,
  restartPending: false,
  patch: { old: 3, new: 1, other: 0 },
};
const READY: AuthorityStatus = { ...BEHIND, agents: { oldOnly: 0, both: 8, newOnly: 0, notReporting: 0, other: 0 } };
const SWITCHED: AuthorityStatus = { ...READY, phase: "switched" };

function routes(a: AuthorityStatus, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(sessionView()),
    ...unreportedRoutes(),
    "GET /settings/job-key": ok(QUIET),
    "GET /settings/incident/authority": ok(a),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("The certificate authority", () => {
  it("is not shown when the server does not use its own authority", async () => {
    installFakeApi({ ...baseRoutes(sessionView()), ...unreportedRoutes(), "GET /settings/job-key": ok(QUIET) } as Parameters<typeof installFakeApi>[0]);
    renderApp("/settings?tab=job-key");
    await screen.findByText("1a2b 3c4d");
    expect(screen.queryByText("The certificate authority")).not.toBeInTheDocument();
  });

  it("begins a replacement after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(NONE, { "POST /settings/incident/authority/begin": ok(BEHIND) }));
    renderApp("/settings?tab=job-key");
    await user.click(await screen.findByRole("button", { name: "Make a new authority…" }));
    await user.click(within(await screen.findByRole("dialog", { name: "Make a new authority?" })).getByRole("button", { name: "Make it" }));
    await waitFor(() => expect(server.call("POST /settings/incident/authority/begin")).toBeTruthy());
  });

  it("will not switch while agents trust the old authority alone, but can ask again or switch anyway", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(BEHIND, { "POST /settings/incident/authority/resend": ok(BEHIND), "POST /settings/incident/authority/switch": ok(SWITCHED) }),
    );
    renderApp("/settings?tab=job-key");
    expect(await screen.findByText("Old only 2")).toBeInTheDocument();
    expect(screen.getByText("Not reporting 1")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Switch to the new authority…" })).toBeDisabled();
    await user.click(screen.getByRole("button", { name: "Ask the agents again" }));
    await waitFor(() => expect(server.call("POST /settings/incident/authority/resend")).toBeTruthy());
    await user.click(screen.getByRole("button", { name: "Switch anyway…" }));
    const dialog = await screen.findByRole("dialog", { name: "Switch while agents are behind?" });
    expect(within(dialog).getByText(/3 agents do not trust the new authority/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Switch anyway" }));
    await waitFor(() => expect(server.call("POST /settings/incident/authority/switch").body).toEqual({ strand: true }));
  });

  it("switches when every agent trusts both, and rolls back before that", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(READY, { "POST /settings/incident/authority/switch": ok(SWITCHED), "POST /settings/incident/authority/rollback": ok(NONE) }));
    renderApp("/settings?tab=job-key");
    const sw = await screen.findByRole("button", { name: "Switch to the new authority…" });
    expect(sw).toBeEnabled();
    expect(screen.queryByRole("button", { name: "Switch anyway…" })).not.toBeInTheDocument();
    await user.click(sw);
    await user.click(within(await screen.findByRole("dialog", { name: "Switch to the new authority?" })).getByRole("button", { name: "Switch" }));
    await waitFor(() => expect(server.call("POST /settings/incident/authority/switch").body).toEqual({}));
    await user.click(screen.getByRole("button", { name: "Roll back…" }));
    await user.click(within(await screen.findByRole("dialog", { name: "Undo the replacement?" })).getByRole("button", { name: "Roll back" }));
    await waitFor(() => expect(server.call("POST /settings/incident/authority/rollback")).toBeTruthy());
  });

  it("finishes only once the server restarted with the new authority", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SWITCHED, { "POST /settings/incident/authority/finish": ok(NONE) }));
    renderApp("/settings?tab=job-key");
    const finish = await screen.findByRole("button", { name: "Finish: delete the old authority…" });
    expect(finish).toBeEnabled();
    await user.click(finish);
    await user.click(within(await screen.findByRole("dialog", { name: "Delete the old authority?" })).getByRole("button", { name: "Delete it" }));
    await waitFor(() => expect(server.call("POST /settings/incident/authority/finish")).toBeTruthy());
  });

  it("says the server is restarting, and holds Finish back", async () => {
    installFakeApi(routes({ ...SWITCHED, restartPending: true }));
    renderApp("/settings?tab=job-key");
    expect(await screen.findByText(/The server is restarting/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Finish: delete the old authority…" })).toBeDisabled();
  });

  it("counts the patching agents, which move by themselves", async () => {
    installFakeApi(routes(BEHIND));
    renderApp("/settings?tab=job-key");
    const line = await screen.findByLabelText("Patching agents by authority");
    expect(line).toHaveTextContent("3 on the old, 1 on the new");
    expect(line).toHaveTextContent("move by themselves");
  });

  it("shows the old authority being taken out of the agents' trust after the finish, and asks again", async () => {
    const user = userEvent.setup();
    const removal = { old: "aaaaaaaaaaaaaaaaaaaaaaaa", at: "2026-12-03T10:00:00Z", remaining: 3, total: 8 };
    const server = installFakeApi(
      routes({ ...NONE, removal }, { "POST /settings/incident/authority/remove": ok({ ...NONE, removal: { ...removal, remaining: 1 } }) }),
    );
    renderApp("/settings?tab=job-key");
    expect(await screen.findByText("Taking the old authority out of the agents' trust")).toBeInTheDocument();
    expect(screen.getByText(/3 of 8 agents seen in the last 30 days still list it/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Ask the agents again" }));
    await waitFor(() => expect(server.call("POST /settings/incident/authority/remove")).toBeTruthy());
  });

  it("says when no agent lists the old authority any more", async () => {
    installFakeApi(routes({ ...NONE, removal: { old: "aaaaaaaaaaaaaaaaaaaaaaaa", at: "2026-12-03T10:00:00Z", remaining: 0, total: 8 } }));
    renderApp("/settings?tab=job-key");
    expect(await screen.findByText("The old authority is out of every agent's trust")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Ask the agents again" })).not.toBeInTheDocument();
  });
});
