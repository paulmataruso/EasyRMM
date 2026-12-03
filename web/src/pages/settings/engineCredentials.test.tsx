import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { EngineCredentialsResult, EngineCredentialsStatus, JobKeyStatus } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { renderApp } from "../../test/render";

// Replacing the patching engine's credentials from Settings > Job key, through the host updater (ADR-0057, "Amended 2026-12-03").

const QUIET: JobKeyStatus = {
  floor: 1,
  keys: [{ generation: 1, fingerprint: "1a2b 3c4d", reason: "initial", createdAt: "2026-10-01T09:00:00Z", held: true }],
  servers: [],
};

const RESULT: EngineCredentialsResult = {
  id: "r1",
  op: "replace",
  by: "alice",
  statements: true,
  keyRing: true,
  step: "restarting the server and the engine",
  result: "replaced",
  started: "2026-12-03T09:00:00Z",
  ended: "2026-12-03T09:01:00Z",
  kept: true,
};

function routes(engine: EngineCredentialsStatus, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(sessionView()),
    ...unreportedRoutes(),
    "GET /settings/job-key": ok(QUIET),
    "GET /settings/incident/engine-credentials": ok(engine),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("The patching engine's credentials", () => {
  it("is not shown where there is no patching engine", async () => {
    installFakeApi({ ...baseRoutes(sessionView()), ...unreportedRoutes(), "GET /settings/job-key": ok(QUIET) } as Parameters<typeof installFakeApi>[0]);
    renderApp("/settings?tab=job-key");
    await screen.findByText("1a2b 3c4d");
    expect(screen.queryByText("The patching engine's credentials")).not.toBeInTheDocument();
  });

  it("says when the host updater takes no requests yet", async () => {
    installFakeApi(routes({ available: false }));
    renderApp("/settings?tab=job-key");
    expect(await screen.findByText("The host updater does not take requests from the console yet")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Replace…" })).not.toBeInTheDocument();
  });

  it("replaces what was chosen after a confirmation, and says it waits for the updater", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ available: true }, { "POST /settings/incident/engine-credentials/replace": ok({ available: true, requestId: "r1" }) }));
    renderApp("/settings?tab=job-key");
    await user.click(await screen.findByLabelText(/The engine's key ring/));
    await user.click(screen.getByRole("button", { name: "Replace…" }));
    const dialog = await screen.findByRole("dialog", { name: "Replace the patching engine's credentials?" });
    await user.click(within(dialog).getByRole("button", { name: "Replace" }));
    await waitFor(() => expect(server.call("POST /settings/incident/engine-credentials/replace")).toBeTruthy());
    expect(server.call("POST /settings/incident/engine-credentials/replace")).toMatchObject({ body: { statements: true, keyRing: false } });
    expect(await screen.findByText("Waiting for the host updater")).toBeInTheDocument();
  });

  it("cannot replace with nothing chosen", async () => {
    const user = userEvent.setup();
    installFakeApi(routes({ available: true }));
    renderApp("/settings?tab=job-key");
    await user.click(await screen.findByLabelText(/The statements key/));
    await user.click(screen.getByLabelText(/The engine's key ring/));
    expect(screen.getByRole("button", { name: "Replace…" })).toBeDisabled();
  });

  it("shows the result, and finishes or rolls back what the updater kept", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(
        { available: true, last: RESULT },
        {
          "POST /settings/incident/engine-credentials/finish": ok({ available: true, requestId: "r2", last: RESULT }),
          "POST /settings/incident/engine-credentials/rollback": ok({ available: true, requestId: "r3", last: RESULT }),
        },
      ),
    );
    renderApp("/settings?tab=job-key");
    expect(await screen.findByText("Replaced")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Roll back…" }));
    let dialog = await screen.findByRole("dialog", { name: "Put the old credentials back?" });
    await user.click(within(dialog).getByRole("button", { name: "Put them back" }));
    await waitFor(() => expect(server.call("POST /settings/incident/engine-credentials/rollback")).toBeTruthy());
    expect(await screen.findByText("Waiting for the host updater")).toBeInTheDocument();
  });

  it("shows why a replacement failed", async () => {
    installFakeApi(routes({ available: true, last: { ...RESULT, result: "failed", kept: false, reason: "the engine is not healthy; the old credentials are back" } }));
    renderApp("/settings?tab=job-key");
    expect(await screen.findByText("The replacement failed")).toBeInTheDocument();
    expect(screen.getByText(/the old credentials are back/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Replace…" })).toBeInTheDocument();
  });
});
