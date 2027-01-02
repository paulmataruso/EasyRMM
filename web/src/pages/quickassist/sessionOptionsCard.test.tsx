import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// Settings: Quick Assist session options (ADR-0145 C) — who gives the six-digit code.

function routes(codeFromTech = false) {
  return {
    ...baseRoutes(sessionView()),
    ...unreportedRoutes(),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /quickassist/settings": ok({
      mode: "own_test", defaultLifeMinutes: 1440,
      idleMinutes: 30, maxSessionHours: 8, retentionDays: 30, bucketBurst: 5, bucketRefillMinutes: 3, waitingCap: 20, permanentLinkCap: 5,
      engineDefaults: { windows: "meshagent", linux: "meshagent" },
    }),
    "GET /quickassist/branding": ok({ title: "", message: "", hasLogo: false }),
    "GET /quickassist/session-options": ok({ codeFromTech }),
    "PUT /quickassist/session-options": ok({ codeFromTech: !codeFromTech }),
    "GET /settings/eventlog-files": ok({ used: 1, limit: 2 ** 30 }),
    "GET /settings/package-search": ok({ enabled: true }),
    "GET /support-portal/settings": ok({ enabled: false, headline: "", message: "", url: "https://rmm.example.com/support" }),
  };
}

const card = () => within(screen.getByRole("region", { name: "Quick Assist session options" }));

describe("Settings > Quick Assist session options", () => {
  it("reflects the server and turns the reverse-code mode on", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes(false));
    renderApp("/settings?tab=general");
    const toggle = await waitFor(() => card().getByRole("checkbox", { name: /The technician gives the code/ }));
    expect(toggle).not.toBeChecked();
    await user.click(toggle);
    await waitFor(() => expect(server.callsTo("PUT /quickassist/session-options").map((c) => c.body)).toEqual([{ codeFromTech: true }]));
  });

  it("shows the mode on when the server has it on", async () => {
    installFakeApi(routes(true));
    renderApp("/settings?tab=general");
    await waitFor(() => expect(card().getByRole("checkbox", { name: /The technician gives the code/ })).toBeChecked());
  });
});
