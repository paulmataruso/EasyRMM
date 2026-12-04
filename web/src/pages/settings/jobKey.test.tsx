import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { JobKeyStatus } from "../../api/types";
import { baseRoutes, installFakeApi, noContent, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { renderApp } from "../../test/render";

// Settings > Job key (ADR-0057): the ring, and rotating it from the console.

const SUPER = sessionView();
const ORG_ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "org.manage", "user.manage", "user.view", "site.view", "device.view"] });

const SERVERS = [{ id: "srv-1", version: "1.0.0-rc.12", startedAt: "2026-12-01T08:00:00Z", reloadedAt: "2026-12-01T08:00:00Z", held: false }];
const QUIET: JobKeyStatus = {
  floor: 1,
  keys: [{ generation: 1, fingerprint: "1a2b 3c4d", reason: "initial", createdAt: "2026-10-01T09:00:00Z", held: true }],
  servers: SERVERS,
};
const LONG_AGO = "2026-11-01T09:00:00Z";
const UNDER_WAY: JobKeyStatus = {
  floor: 1,
  keys: [
    { generation: 1, fingerprint: "1a2b 3c4d", reason: "initial", createdAt: "2026-10-01T09:00:00Z", held: true },
    { generation: 2, fingerprint: "5e6f 7a8b", reason: "planned", createdAt: LONG_AGO, held: true },
  ],
  servers: SERVERS,
  rotation: { generation: 2, reason: "planned", startedAt: LONG_AGO, mayFinishAt: "2026-11-02T09:00:00Z", devicesReporting: 7, devicesTotal: 10 },
};
const TOO_EARLY: JobKeyStatus = {
  ...UNDER_WAY,
  rotation: { ...UNDER_WAY.rotation!, mayFinishAt: "2099-01-01T00:00:00Z" },
};
const LOST: JobKeyStatus = {
  floor: 2,
  keys: [
    { generation: 1, fingerprint: "1a2b 3c4d", reason: "initial", createdAt: "2026-10-01T09:00:00Z", lostAt: "2026-11-20T09:00:00Z", held: false },
    { generation: 2, fingerprint: "5e6f 7a8b", reason: "compromised", createdAt: LONG_AGO, held: true },
  ],
  servers: [],
};

function routes(session: ReturnType<typeof sessionView>, status: JobKeyStatus, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(session),
    ...unreportedRoutes(),
    "GET /settings/job-key": ok(status),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("Settings > Job key", () => {
  it("shows the keys and servers, and offers to start a rotation when none is under way", async () => {
    installFakeApi(routes(SUPER, QUIET));
    renderApp("/settings?tab=job-key");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("1a2b 3c4d")).toBeInTheDocument();
    expect(main.getByText("In use")).toBeInTheDocument();
    expect(main.getByText("srv-1")).toBeInTheDocument();
    expect(main.getByText(/No rotation is under way/)).toBeInTheDocument();
    // The only key is the newest: it cannot be forgotten.
    expect(main.queryByRole("button", { name: "Forget" })).not.toBeInTheDocument();
  });

  it("starts a planned rotation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, QUIET, { "POST /settings/job-key/rotate": () => ({ status: 201, body: {} }) }));
    renderApp("/settings?tab=job-key");
    await user.click(await screen.findByRole("button", { name: "Rotate the key…" }));
    const dialog = await screen.findByRole("dialog", { name: "Rotate the job key" });
    await user.click(within(dialog).getByRole("button", { name: "Make the new key" }));
    await waitFor(() => expect(server.call("POST /settings/job-key/rotate").body).toEqual({ reason: "planned" }));
  });

  it("asks for agreement before a rotation for a leak", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, QUIET, { "POST /settings/job-key/rotate": () => ({ status: 201, body: {} }) }));
    renderApp("/settings?tab=job-key");
    await user.click(await screen.findByRole("button", { name: "Rotate the key…" }));
    const dialog = await screen.findByRole("dialog", { name: "Rotate the job key" });
    await user.click(within(dialog).getByRole("radio", { name: /The key leaked/ }));
    const make = within(dialog).getByRole("button", { name: "Make the new key" });
    expect(make).toBeDisabled();
    await user.click(within(dialog).getByRole("checkbox", { name: /every older key is marked compromised/ }));
    await user.click(make);
    await waitFor(() => expect(server.call("POST /settings/job-key/rotate").body).toEqual({ reason: "compromised" }));
  });

  it("shows how many agents have the new key, and finishes once a backup is confirmed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(SUPER, UNDER_WAY, { "POST /settings/job-key/finish": () => ({ status: 200, body: { devicesMoved: 7, devicesNotMoved: 3 } }) }),
    );
    renderApp("/settings?tab=job-key");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("7 of 10 agents report the new key.")).toBeInTheDocument();
    expect(main.getByText("Rotation under way")).toBeInTheDocument();
    // Only a leak may start while a rotation runs.
    expect(main.queryByRole("button", { name: "Rotate the key…" })).not.toBeInTheDocument();
    await user.click(main.getByRole("button", { name: "Finish the rotation…" }));
    const dialog = await screen.findByRole("dialog", { name: "Finish the rotation" });
    const finish = within(dialog).getByRole("button", { name: "Finish the rotation" });
    expect(finish).toBeDisabled();
    await user.click(within(dialog).getByRole("checkbox", { name: /took a backup/ }));
    await user.click(finish);
    await waitFor(() => expect(server.call("POST /settings/job-key/finish").body).toEqual({ backupTakenSinceStart: true }));
    expect(await screen.findByText(/7 agents have the new key; 3 follow/)).toBeInTheDocument();
  });

  it("will not finish before the 24 hours have passed", async () => {
    installFakeApi(routes(SUPER, TOO_EARLY));
    renderApp("/settings?tab=job-key");
    const button = await screen.findByRole("button", { name: "Finish the rotation…" });
    expect(button).toBeDisabled();
  });

  it("forgets an older key after the person confirms", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(SUPER, UNDER_WAY, { "POST /settings/job-key/forget": () => ({ status: 200, body: { devicesNeedingRepinning: 2 } }) }));
    renderApp("/settings?tab=job-key");
    await user.click(await screen.findByRole("button", { name: "Forget" }));
    const dialog = await screen.findByRole("dialog", { name: "Forget key 1?" });
    await user.click(within(dialog).getByRole("button", { name: "Forget the key" }));
    await waitFor(() => expect(server.call("POST /settings/job-key/forget").body).toEqual({ generation: 1, strandDevices: false }));
    expect(await screen.findByText(/2 devices must be enrolled again/)).toBeInTheDocument();
  });

  it("refuses to forget a key while devices would be stranded, until the person accepts it", async () => {
    const user = userEvent.setup();
    let calls = 0;
    const server = installFakeApi(
      routes(SUPER, UNDER_WAY, {
        "POST /settings/job-key/forget": () => {
          calls += 1;
          return calls === 1
            ? { status: 409, body: { error: { code: "job_key_strands_devices", message: "Devices trust only this key.", counts: { devices: 3 } } } }
            : { status: 200, body: { devicesNeedingRepinning: 3 } };
        },
      }),
    );
    renderApp("/settings?tab=job-key");
    await user.click(await screen.findByRole("button", { name: "Forget" }));
    const dialog = await screen.findByRole("dialog", { name: "Forget key 1?" });
    await user.click(within(dialog).getByRole("button", { name: "Forget the key" }));
    await user.click(await within(dialog).findByRole("checkbox", { name: /Forget it anyway.*3 devices/ }));
    await user.click(within(dialog).getByRole("button", { name: "Forget the key" }));
    await waitFor(() => expect(calls).toBe(2));
    expect(server.callsTo("POST /settings/job-key/forget").map((c) => c.body)).toEqual([{ generation: 1, strandDevices: false }, { generation: 1, strandDevices: true }]);
  });

  it("recovers or replaces a lost key", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes(SUPER, LOST, {
        "POST /settings/job-key/recover": () => ({ status: 200, body: { devicesNoLongerNeedingRepinning: 1 } }),
        "POST /settings/job-key/replace-lost": () => ({ status: 201, body: { lost: [1] } }),
      }),
    );
    renderApp("/settings?tab=job-key");
    await user.click(await screen.findByRole("button", { name: "Recover" }));
    await user.click(within(await screen.findByRole("dialog", { name: "Recover key 1?" })).getByRole("button", { name: "Recover the key" }));
    await waitFor(() => expect(server.call("POST /settings/job-key/recover").body).toEqual({ generation: 1 }));

    await user.click(await screen.findByRole("button", { name: "Replace the lost key…" }));
    await user.click(within(await screen.findByRole("dialog", { name: "Replace the lost key?" })).getByRole("button", { name: "Make a new key" }));
    await waitFor(() => expect(server.callsTo("POST /settings/job-key/replace-lost")).toHaveLength(1));
  });

  it("is not offered to someone who is not a super administrator", async () => {
    installFakeApi(routes(ORG_ADMIN, QUIET, { "GET /users": ok({ items: [], total: 0 }), "GET /audit": noContent }));
    renderApp("/settings?tab=job-key");
    await screen.findByRole("main");
    expect(screen.queryByText("Rotation")).not.toBeInTheDocument();
  });
});
