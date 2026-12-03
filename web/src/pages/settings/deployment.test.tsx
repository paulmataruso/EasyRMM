import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { UpdaterStatus } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { renderApp } from "../../test/render";

const main = () => within(screen.getByRole("main"));

const IDLE: UpdaterStatus = {
  installed: true,
  held: false,
  version: "v1.2.3",
  requestsEnabled: true,
  running: "v1.2.3",
  previous: "v1.2.2",
  channel: "stable",
  updated: new Date().toISOString(),
  rollback: { to: "v1.2.2", since: "2026-11-27T10:00:00Z", until: "2026-11-29T10:00:00Z" },
  needsRoom: { version: "v1.3.0", short: 1000, path: "/srv/easyrmm" },
};

describe("deployment settings", () => {
  it("shows the updater and asks for an upgrade with a version", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /updater/status": ok(IDLE),
      "POST /updater/request": { status: 202, body: { id: "r1" } },
      "GET /audit": ok({ items: [] }),
    });
    renderApp("/settings?tab=deployment");

    expect(await screen.findByRole("heading", { name: "Deployment", level: 1 })).toBeInTheDocument();
    expect((await main().findAllByText("v1.2.3")).length).toBeGreaterThan(0);
    expect(main().getByText("Installed")).toBeInTheDocument();
    expect(main().getByText("stable")).toBeInTheDocument();
    expect(main().getByText("Rollback available")).toBeInTheDocument();
    expect(main().getByText(/v1\.3\.0 needs more room/)).toBeInTheDocument();
    expect(screen.queryByTestId("upgrade-banner")).not.toBeInTheDocument();

    await user.click(main().getByRole("button", { name: "Upgrade…" }));
    const dialog = within(await screen.findByRole("dialog"));
    await user.type(dialog.getByLabelText(/Version/), "v1.3.0");
    await user.click(dialog.getByRole("button", { name: "Upgrade" }));
    await screen.findByText(/Upgrade requested/);
    expect(server.callsTo("POST /updater/request")[0]?.body).toEqual({ action: "upgrade", version: "v1.3.0" });
  });

  it("asks for a rollback after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /updater/status": ok(IDLE),
      "POST /updater/request": { status: 202, body: { id: "r2" } },
      "GET /audit": ok({ items: [] }),
    });
    renderApp("/settings?tab=deployment");

    await screen.findByRole("heading", { name: "Deployment", level: 1 });
    await user.click(await main().findByRole("button", { name: "Roll back…" }));
    const dialog = within(await screen.findByRole("dialog"));
    expect(dialog.getByText(/restores the backup/)).toBeInTheDocument();
    await user.click(dialog.getByRole("button", { name: "Roll back" }));
    await screen.findByText(/Rollback requested/);
    expect(server.callsTo("POST /updater/request")[0]?.body).toEqual({ action: "rollback" });
  });

  it("shows an attempt in progress, with the banner, and no actions", async () => {
    installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /updater/status": ok({
        ...IDLE,
        rollback: undefined,
        needsRoom: undefined,
        attempt: { id: "a1", action: "upgrade", by: "automatic", from: "v1.2.3", to: "v1.3.0", step: "backup", result: "running", started: new Date().toISOString() },
      }),
    });
    renderApp("/settings?tab=deployment");

    await screen.findByRole("heading", { name: "Deployment", level: 1 });
    expect(await main().findByText("Attempt in progress")).toBeInTheDocument();
    expect(main().getByText("Backing up")).toBeInTheDocument();
    const banner = await screen.findByTestId("upgrade-banner");
    expect(banner).toHaveTextContent("EasyRMM is being upgraded…");
    expect(banner).toHaveTextContent("Backing up to v1.3.0");
    expect(main().getByRole("button", { name: "Upgrade…" })).toBeDisabled();
    expect(main().queryByRole("button", { name: "Roll back…" })).not.toBeInTheDocument();
  });

  it("says so when the updater is not installed", async () => {
    installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /updater/status": ok({ installed: false, held: false, version: "v1.2.3", requestsEnabled: false }),
    });
    renderApp("/settings?tab=deployment");

    await screen.findByRole("heading", { name: "Deployment", level: 1 });
    expect(await main().findByText("Not installed")).toBeInTheDocument();
    expect(main().getByRole("button", { name: "Upgrade…" })).toBeDisabled();
  });

  it("offers the tab to super administrators only", async () => {
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, globalPermissions: ["settings.manage"] })),
      "GET /settings/certificates": ok({ mode: "env", managed: false }),
      "GET /quickassist/settings": ok({ linkTtlHours: 24 }),
      "GET /settings/eventlog-files": ok({ used: 0, limit: 10 * 2 ** 30 }),
    });
    renderApp("/settings?tab=general");
    await screen.findByRole("heading", { name: "General", level: 1 });
    expect(await screen.findByRole("link", { name: "Certificates" })).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "Deployment" })).not.toBeInTheDocument();
  });
});
