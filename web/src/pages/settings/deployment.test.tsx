import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { UpdaterRelease, UpdaterStatus } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { renderApp } from "../../test/render";

const main = () => within(screen.getByRole("main"));

const RELEASES: UpdaterRelease[] = [
  { version: "v1.4.0", kind: "release", relation: "newer", verified: false, problem: "the attestation does not match" },
  { version: "v1.3.1", kind: "release", relation: "newer", verified: true, commit: "0123456789abcdef", notes: "Fixes <b>things</b>.", failed: true },
  { version: "v1.3.0", kind: "release", relation: "newer", verified: true, commit: "abcdef0123456789", notes: "Adds the updates page.", stop: "v1.2.9" },
  { version: "v1.3.0-rc.1", kind: "release candidate", relation: "newer", verified: true, commit: "fedcba9876543210" },
  { version: "v1.2.3", kind: "release", relation: "running", verified: true },
  { version: "v1.2.2", kind: "release", relation: "older", verified: true },
];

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
  releases: { checked: new Date().toISOString(), channel: "stable", running: "v1.2.3", releases: RELEASES },
};

function routes(status: UpdaterStatus, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(sessionView()),
    "GET /updater/status": ok(status),
    "POST /updater/request": { status: 202, body: { id: "r1" } },
    "GET /audit": ok({ items: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("updates", () => {
  it("lists the verified releases with their notes, and upgrades to one", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(IDLE));
    renderApp("/settings?tab=deployment");

    expect(await screen.findByRole("heading", { name: "Updates", level: 1 })).toBeInTheDocument();
    expect(await main().findByText("Installed")).toBeInTheDocument();
    expect(main().getAllByText("stable").length).toBeGreaterThan(0);
    expect(main().getByText(/v1\.3\.0 needs more room/)).toBeInTheDocument();
    expect(screen.queryByTestId("upgrade-banner")).not.toBeInTheDocument();

    // An unverified version cannot be chosen, and says why; a required stop is named.
    const bad = within(screen.getByTestId("release-v1.4.0"));
    expect(bad.getByText("Not verified")).toBeInTheDocument();
    expect(bad.getByText("the attestation does not match")).toBeInTheDocument();
    expect(bad.getByRole("button", { name: "Upgrade to v1.4.0" })).toBeDisabled();
    const stop = within(screen.getByTestId("release-v1.3.0"));
    expect(stop.getByText("v1.2.9")).toBeInTheDocument();
    expect(stop.getByRole("button", { name: "Upgrade to v1.3.0" })).toBeDisabled();
    // The running and older versions have no button.
    expect(within(screen.getByTestId("release-v1.2.3")).getByText("Running")).toBeInTheDocument();
    expect(within(screen.getByTestId("release-v1.2.3")).queryByRole("button")).not.toBeInTheDocument();
    expect(within(screen.getByTestId("release-v1.2.2")).queryByRole("button")).not.toBeInTheDocument();

    // Notes are text, never markup.
    const row = within(screen.getByTestId("release-v1.3.1"));
    expect(row.getByText("Failed before")).toBeInTheDocument();
    await user.click(row.getByText("Release notes"));
    expect(row.getByText("Fixes <b>things</b>.")).toBeInTheDocument();

    await user.click(row.getByRole("button", { name: "Upgrade to v1.3.1" }));
    const dialog = within(await screen.findByRole("dialog"));
    expect(dialog.getByText("Upgrade to v1.3.1")).toBeInTheDocument();
    await user.click(dialog.getByRole("button", { name: "Upgrade" }));
    await screen.findByText(/Upgrade to v1\.3\.1 requested/);
    expect(server.callsTo("POST /updater/request")[0]?.body).toEqual({ action: "upgrade", version: "v1.3.1" });
  });

  it("asks for a fresh look at the channel", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(IDLE));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    await user.click(await main().findByRole("button", { name: "Check now" }));
    await screen.findByText("Looking at the channel.");
    expect(server.callsTo("POST /updater/request")[0]?.body).toEqual({ action: "check" });
  });

  it("asks for a rollback after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(IDLE));
    renderApp("/settings?tab=deployment");

    await screen.findByRole("heading", { name: "Updates", level: 1 });
    await user.click(await main().findByRole("button", { name: "Roll back…" }));
    const dialog = within(await screen.findByRole("dialog"));
    expect(dialog.getByText(/restores the backup/)).toBeInTheDocument();
    await user.click(dialog.getByRole("button", { name: "Roll back" }));
    await screen.findByText(/Rollback requested/);
    expect(server.callsTo("POST /updater/request")[0]?.body).toEqual({ action: "rollback" });
  });

  it("hides Roll back, with the reason, when agents moved since the backup", async () => {
    const blocked = { ...IDLE, rollback: { ...IDLE.rollback!, blocked: ["Agents moved to a signing key made after this backup."] } };
    installFakeApi(routes(blocked));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect(await main().findByText("Rolling back would strand agents")).toBeInTheDocument();
    expect(main().getByText(/signing key made after this backup/)).toBeInTheDocument();
    expect(main().getByText(/rollback --strand-agents/)).toBeInTheDocument();
    expect(main().getByRole("button", { name: "Roll back…" })).toBeDisabled();
  });

  it("shows why the server refused", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(IDLE, { "POST /updater/request": fail(409, "updater_busy", "An upgrade or a rollback is under way. Wait for its result.") }));
    renderApp("/settings?tab=deployment");
    await user.click(await within(await screen.findByTestId("release-v1.3.1")).findByRole("button", { name: "Upgrade to v1.3.1" }));
    await user.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Upgrade" }));
    expect(await screen.findByText("An upgrade or a rollback is under way. Wait for its result.")).toBeInTheDocument();
  });

  it("shows an attempt in progress with its step, the banner, and no actions", async () => {
    installFakeApi(
      routes({
        ...IDLE,
        needsRoom: undefined,
        attempt: { id: "a1", action: "upgrade", by: "the console, for alex", from: "v1.2.3", to: "v1.3.1", step: "backup", result: "running", started: new Date().toISOString() },
      }),
    );
    renderApp("/settings?tab=deployment");

    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect(await main().findByText("In progress")).toBeInTheDocument();
    expect(main().getAllByText("Backing up").length).toBeGreaterThan(0);
    expect(main().getByText("Step 4 of 7")).toBeInTheDocument();
    expect(main().getByRole("progressbar", { name: "Upgrade progress" })).toHaveAttribute("value", "4");
    const banner = await screen.findByTestId("upgrade-banner");
    expect(banner).toHaveTextContent("EasyRMM is being upgraded…");
    expect(banner).toHaveTextContent("Backing up to v1.3.1");
    expect(main().getByRole("button", { name: "Upgrade to v1.3.1" })).toBeDisabled();
    expect(main().getByRole("button", { name: "Roll back…" })).toBeDisabled();
  });

  it("shows the result of the last attempt, failed or rolled back", async () => {
    installFakeApi(
      routes({
        ...IDLE,
        attempt: {
          id: "a1",
          action: "upgrade",
          by: "the console, for alex",
          from: "v1.2.3",
          to: "v1.3.1",
          step: "start-held",
          result: "rolled-back",
          reason: "the server did not turn healthy",
          started: "2026-11-28T10:00:00Z",
          ended: "2026-11-28T10:20:00Z",
        },
      }),
    );
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect(await main().findByText("Last attempt")).toBeInTheDocument();
    expect(main().getByText("Rolled back")).toBeInTheDocument();
    expect(main().getByText("the server did not turn healthy")).toBeInTheDocument();
    expect(main().getByRole("button", { name: "Upgrade to v1.3.1" })).toBeEnabled();
  });

  it("shows a waiting and a refused request", async () => {
    const waiting = { id: "q", action: "upgrade", version: "v1.3.1", by: "alex", state: "waiting", at: new Date().toISOString() } as const;
    installFakeApi(routes({ ...IDLE, request: waiting }));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect(await main().findByText("The upgrade to v1.3.1 is waiting for the updater")).toBeInTheDocument();
    expect(main().getByRole("button", { name: "Upgrade to v1.3.1" })).toBeDisabled();
  });

  it("shows a refused request, and offers the upgrade again", async () => {
    const waiting = { id: "q", action: "upgrade", version: "v1.3.1", by: "alex", state: "waiting", at: new Date().toISOString() } as const;
    installFakeApi(routes({ ...IDLE, request: { ...waiting, state: "refused", reason: "An upgrade began at 10:00; the console asks for at most one an hour." } }));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect(await main().findByText("The upgrade to v1.3.1 was not carried out")).toBeInTheDocument();
    expect(main().getByText(/at most one an hour/)).toBeInTheDocument();
    expect(main().getByRole("button", { name: "Upgrade to v1.3.1" })).toBeEnabled();
  });

  it("explains a list the updater has not made", async () => {
    installFakeApi(routes({ ...IDLE, releases: undefined }));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect(await main().findByText(/has not listed the releases yet/)).toBeInTheDocument();
  });

  it("explains a list that could not be refreshed", async () => {
    installFakeApi(routes({ ...IDLE, releases: { checked: new Date().toISOString(), channel: "stable", releases: [], error: "no network" } }));
    renderApp("/settings?tab=deployment");
    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect(await main().findByText("The channel could not be read")).toBeInTheDocument();
    expect(main().getByText(/no network/)).toBeInTheDocument();
    expect(main().getByText(/offers no release/)).toBeInTheDocument();
  });

  it("says so when the updater is not installed", async () => {
    installFakeApi(routes({ installed: false, held: false, version: "v1.2.3", requestsEnabled: false }));
    renderApp("/settings?tab=deployment");

    await screen.findByRole("heading", { name: "Updates", level: 1 });
    expect((await main().findAllByText("Not installed")).length).toBeGreaterThan(0);
    expect(main().getByText(/run from the host with setup.sh --upgrade/)).toBeInTheDocument();
    expect(main().getByRole("button", { name: "Check now" })).toBeDisabled();
  });

  it("offers the tab to super administrators only", async () => {
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, globalPermissions: ["settings.manage"] })),
      "GET /settings/certificates": ok({ mode: "env", managed: false }),
      "GET /settings/package-search": ok({ enabled: true }),
      "GET /quickassist/settings": ok({ linkTtlHours: 24 }),
      "GET /quickassist/branding": ok({ title: "", message: "", hasLogo: false }),
      "GET /quickassist/session-options": ok({ codeFromTech: false }),
      "GET /support-portal/settings": ok({ enabled: false, headline: "", message: "", url: "https://rmm.example.com/support" }),
      "GET /settings/eventlog-files": ok({ used: 0, limit: 10 * 2 ** 30 }),
    });
    renderApp("/settings?tab=general");
    await screen.findByRole("heading", { name: "General", level: 1 });
    expect(await screen.findByRole("link", { name: "Certificates" })).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "Updates" })).not.toBeInTheDocument();
  });
});
