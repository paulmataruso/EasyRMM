import { describe, expect, it } from "vitest";
import { screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// Settings > General (ADR-0080): the app-wide default life of a new Quick Assist link.

function routes() {
  return {
    ...baseRoutes(sessionView()),
    ...unreportedRoutes(),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /quickassist/settings": ok({
      mode: "own_test", defaultLifeMinutes: 1440,
      idleMinutes: 30, maxSessionHours: 8, retentionDays: 30, bucketBurst: 5, bucketRefillMinutes: 3, waitingCap: 20, permanentLinkCap: 5,
      engineDefaults: { windows: "meshagent", linux: "meshagent" },
    }),
    "PUT /quickassist/settings": ok({ mode: "own_test" }),
    "GET /quickassist/branding": ok({ title: "", message: "", hasLogo: false }),
    "GET /quickassist/session-options": ok({ codeFromTech: false }),
    "GET /support-portal/settings": ok({ enabled: false, headline: "", message: "", url: "https://rmm.example.com/support" }),
    "PUT /quickassist/settings/default-life": ok({ minutes: 60 }),
    "GET /settings/eventlog-files": ok({ used: 9 * 2 ** 30, limit: 10 * 2 ** 30 }),
    "PUT /settings/eventlog-files": ok({ used: 9 * 2 ** 30, limit: 20 * 2 ** 30 }),
    "GET /settings/package-search": ok({ enabled: true }),
    "PUT /settings/package-search": ok({ enabled: false }),
  };
}

describe("Settings > General", () => {
  it("shows the default and saves a new one within the bounds only", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings?tab=general");
    const input = await screen.findByLabelText("New link expires after (minutes)");
    await waitFor(() => expect(input).toHaveValue(1440));
    const save = screen.getByRole("button", { name: "Save" });
    await user.clear(input);
    await user.type(input, "10081");
    expect(save).toBeDisabled();
    await user.clear(input);
    await user.type(input, "60");
    expect(save).toBeEnabled();
    await user.click(save);
    await waitFor(() => expect(server.callsTo("PUT /quickassist/settings/default-life").map((c) => c.body)).toEqual([{ minutes: 60 }]));
  });

  it("shows the limits and sends only what changed, within the bounds", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings?tab=general");
    const idle = await screen.findByLabelText("End an idle session after (minutes)");
    await waitFor(() => expect(idle).toHaveValue(30));
    expect(screen.getByLabelText("Longest session (hours)")).toHaveValue(8);
    const save = screen.getByRole("button", { name: "Save limits" });
    await user.clear(idle);
    await user.type(idle, "4");
    expect(save).toBeDisabled();
    await user.clear(idle);
    await user.type(idle, "45");
    expect(save).toBeEnabled();
    await user.click(save);
    await waitFor(() => expect(server.callsTo("PUT /quickassist/settings").map((c) => c.body)).toEqual([{ idleMinutes: 45 }]));
  });

  it("sets the platform's default engine for Windows, and offers Direct for no other system yet", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings?tab=general");
    const windows = await screen.findByLabelText("Windows computers");
    expect(windows).toHaveValue("meshagent");
    expect(screen.getByRole("option", { name: /Direct \(not built for Linux yet\)/ })).toBeDisabled();
    await user.selectOptions(windows, "direct");
    await waitFor(() => expect(server.callsTo("PUT /quickassist/settings").map((c) => c.body)).toEqual([{ engineDefaults: { windows: "direct" } }]));
  });

  it("shows the space the exported event log files take and saves a new limit", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings?tab=general");
    expect(await screen.findByText(/9.00 GiB of 10.00 GiB used \(90%\)/)).toBeInTheDocument();
    expect(screen.getByText(/Nearly full/)).toBeInTheDocument();
    const field = screen.getByLabelText("Space for exported files (GiB)");
    await user.clear(field);
    await user.type(field, "2000");
    expect(screen.getAllByText("Use 0.1 to 1024.").length).toBeGreaterThan(0);
    await user.clear(field);
    await user.type(field, "20");
    await user.click(screen.getByRole("button", { name: "Save space limit" }));
    await waitFor(() => expect(server.callsTo("PUT /settings/eventlog-files").map((c) => c.body)).toEqual([{ limit: 20 * 2 ** 30 }]));
  });

  it("turns the server's package lookups off and on", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings?tab=general");
    const box = await screen.findByRole("checkbox", { name: /Look up Microsoft Office releases and Chocolatey packages/ });
    expect(box).toBeChecked();
    await user.click(box);
    await waitFor(() => expect(server.callsTo("PUT /settings/package-search").map((c) => c.body)).toEqual([{ enabled: false }]));
  });
});
