import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { JobKeyStatus } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { renderApp } from "../../test/render";

// Replacing MeshCentral's keys from Settings > Job key (ADR-0057, "Amended 2026-12-03").

const QUIET: JobKeyStatus = {
  floor: 1,
  keys: [{ generation: 1, fingerprint: "1a2b 3c4d", reason: "initial", createdAt: "2026-10-01T09:00:00Z", held: true }],
  servers: [],
};

function routes(remoteKeys: unknown, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(sessionView()),
    ...unreportedRoutes(),
    "GET /settings/job-key": ok(QUIET),
    "GET /settings/incident/remote-keys": ok(remoteKeys),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("MeshCentral's keys", () => {
  it("is not shown when remote access is off", async () => {
    installFakeApi({ ...baseRoutes(sessionView()), ...unreportedRoutes(), "GET /settings/job-key": ok(QUIET) } as Parameters<typeof installFakeApi>[0]);
    renderApp("/settings?tab=job-key");
    await screen.findByText("1a2b 3c4d");
    expect(screen.queryByText("MeshCentral's keys")).not.toBeInTheDocument();
  });

  it("replaces the keys after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ pending: false, connected: true }, { "POST /settings/incident/remote-keys/replace": ok({ pending: true, connected: false }) }));
    renderApp("/settings?tab=job-key");
    await user.click(await screen.findByRole("button", { name: "Replace the keys…" }));
    const dialog = await screen.findByRole("dialog", { name: "Replace MeshCentral's keys?" });
    await user.click(within(dialog).getByRole("button", { name: "Replace the keys" }));
    await waitFor(() => expect(server.call("POST /settings/incident/remote-keys/replace")).toBeTruthy());
  });

  it("finishes only once MeshCentral accepted the new keys, and can roll back or apply again", async () => {
    const user = userEvent.setup();
    const waiting = { pending: true, replacedAt: "2026-12-03T09:00:00Z", connected: false };
    const server = installFakeApi(
      routes(waiting, {
        "POST /settings/incident/remote-keys/rollback": ok({ pending: false, connected: true }),
        "POST /settings/incident/remote-keys/apply": ok(waiting),
      }),
    );
    renderApp("/settings?tab=job-key");
    expect(await screen.findByText("MeshCentral has not accepted them yet")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Finish: delete the old keys…" })).toBeDisabled();
    await user.click(screen.getByRole("button", { name: "Apply again" }));
    await waitFor(() => expect(server.call("POST /settings/incident/remote-keys/apply")).toBeTruthy());
    await user.click(screen.getByRole("button", { name: "Roll back…" }));
    const dialog = await screen.findByRole("dialog", { name: "Roll back to the old keys?" });
    await user.click(within(dialog).getByRole("button", { name: "Put the old keys back" }));
    await waitFor(() => expect(server.call("POST /settings/incident/remote-keys/rollback")).toBeTruthy());
  });

  it("offers to finish when MeshCentral accepted the keys", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes({ pending: true, replacedAt: "2026-12-03T09:00:00Z", connected: true }, { "POST /settings/incident/remote-keys/finish": ok({ pending: false, connected: true }) }),
    );
    renderApp("/settings?tab=job-key");
    const finish = await screen.findByRole("button", { name: "Finish: delete the old keys…" });
    expect(finish).toBeEnabled();
    await user.click(finish);
    const dialog = await screen.findByRole("dialog", { name: "Delete the old keys?" });
    await user.click(within(dialog).getByRole("button", { name: "Delete the old keys" }));
    await waitFor(() => expect(server.call("POST /settings/incident/remote-keys/finish")).toBeTruthy());
  });
});
