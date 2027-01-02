import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import type { SupportPortalSettings } from "../../api/types";

// Settings: the Instant Support portal — a standing public page break-fix clients are sent to. Its requests belong to
// no organization.

const DEFAULT: SupportPortalSettings = {
  enabled: false,
  headline: "",
  message: "",
  url: "https://rmm.example.com/support",
};

function routes(portal: SupportPortalSettings = DEFAULT) {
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
    "GET /quickassist/session-options": ok({ codeFromTech: false }),
    "GET /settings/eventlog-files": ok({ used: 1, limit: 2 ** 30 }),
    "GET /settings/package-search": ok({ enabled: true }),
    "GET /support-portal/settings": ok(portal),
    "PUT /support-portal/settings": ok(portal),
  };
}

const card = () => screen.getByRole("region", { name: "Instant Support portal" });

describe("Settings > Instant Support portal", () => {
  it("reflects what the server returns", async () => {
    installFakeApi(routes({ enabled: true, headline: "We can help", message: "Call the number on your invoice.", url: "https://rmm.example.com/support" }));
    renderApp("/settings?tab=general");
    await waitFor(() => expect(within(card()).getByLabelText("Headline")).toHaveValue("We can help"));
    expect(within(card()).getByRole("checkbox", { name: /Turn the Instant Support portal on/ })).toBeChecked();
    expect(within(card()).getByLabelText("Message")).toHaveValue("Call the number on your invoice.");
    expect(within(card()).getByLabelText("Public link")).toHaveValue("https://rmm.example.com/support");
    // No organization picker: public-page requests belong to no org.
    expect(within(card()).queryByLabelText(/organization/i)).not.toBeInTheDocument();
  });

  it("saves the enable and text together", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings?tab=general");
    await waitFor(() => expect(within(card()).getByLabelText("Headline")).toBeInTheDocument());
    const save = within(card()).getByRole("button", { name: "Save portal" });
    expect(save).toBeDisabled();

    await user.click(within(card()).getByRole("checkbox", { name: /Turn the Instant Support portal on/ }));
    await user.type(within(card()).getByLabelText("Headline"), "Acme remote support");
    await user.type(within(card()).getByLabelText("Message"), "Start here and read us the code.");
    expect(save).toBeEnabled();
    await user.click(save);
    await waitFor(() =>
      expect(server.callsTo("PUT /support-portal/settings").map((c) => c.body)).toEqual([
        { enabled: true, headline: "Acme remote support", message: "Start here and read us the code." },
      ]),
    );
  });

  it("refuses a headline over the limit", async () => {
    const user = userEvent.setup();
    installFakeApi(routes());
    renderApp("/settings?tab=general");
    const headline = await waitFor(() => within(card()).getByLabelText("Headline"));
    await user.type(headline, "x".repeat(61));
    expect(within(card()).getByText("Use at most 60 characters.")).toBeInTheDocument();
    expect(within(card()).getByRole("button", { name: "Save portal" })).toBeDisabled();
  });
});
