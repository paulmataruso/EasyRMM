import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { DEFAULT_MESSAGE, DEFAULT_TITLE } from "./BrandingCard";

// Settings: the Quick Assist splash's branding (ADR-0080, amended 2026-12-12).

function routes(branding: Record<string, unknown> = { title: "", message: "", hasLogo: false }) {
  return {
    ...baseRoutes(sessionView()),
    ...unreportedRoutes(),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /quickassist/settings": ok({
      mode: "own_test", defaultLifeMinutes: 1440,
      idleMinutes: 30, maxSessionHours: 8, retentionDays: 30, bucketBurst: 5, bucketRefillMinutes: 3, waitingCap: 20, permanentLinkCap: 5,
      engineDefaults: { windows: "meshagent", linux: "meshagent" },
    }),
    "GET /settings/eventlog-files": ok({ used: 1, limit: 2 ** 30 }),
    "GET /settings/package-search": ok({ enabled: true }),
    "GET /support-portal/settings": ok({ enabled: false, headline: "", message: "", url: "https://rmm.example.com/support" }),
    "GET /quickassist/branding": ok(branding),
    "GET /quickassist/session-options": ok({ codeFromTech: false }),
    "PUT /quickassist/branding": ok({ title: "Acme IT", message: "", hasLogo: false }),
    "POST /quickassist/branding/logo": ok({ title: "", message: "", hasLogo: true, logoSha256: "ab" }),
    "DELETE /quickassist/branding/logo": ok({ title: "", message: "", hasLogo: false }),
    "DELETE /quickassist/branding": ok({ title: "", message: "", hasLogo: false }),
  };
}

const preview = () => screen.getByLabelText("Preview of the splash window");

describe("Settings > Quick Assist splash", () => {
  it("previews the default, then the typed text as it is typed", async () => {
    const user = userEvent.setup();
    installFakeApi(routes());
    renderApp("/settings?tab=general");
    await screen.findByLabelText("Title or company name");
    expect(within(preview()).getByTestId("preview-title")).toHaveTextContent(DEFAULT_TITLE);
    expect(within(preview()).getByTestId("preview-message")).toHaveTextContent(DEFAULT_MESSAGE);
    await user.type(screen.getByLabelText("Title or company name"), "Acme IT");
    await user.type(within(screen.getByRole("region", { name: "Quick Assist splash" })).getByLabelText("Message"), "We are here to help.");
    expect(within(preview()).getByTestId("preview-title")).toHaveTextContent("Acme IT");
    expect(within(preview()).getByTestId("preview-message")).toHaveTextContent("We are here to help.");
  });

  it("saves the text, and refuses text over the limits", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ title: "Old", message: "m", hasLogo: false }));
    renderApp("/settings?tab=general");
    const title = await screen.findByLabelText("Title or company name");
    await waitFor(() => expect(title).toHaveValue("Old"));
    const save = screen.getByRole("button", { name: "Save splash" });
    expect(save).toBeDisabled();
    await user.clear(title);
    await user.type(title, "x".repeat(61));
    expect(screen.getAllByText("Use at most 60 characters.").length).toBeGreaterThan(0);
    expect(save).toBeDisabled();
    await user.clear(title);
    await user.type(title, "Acme IT");
    expect(save).toBeEnabled();
    await user.click(save);
    await waitFor(() => expect(server.callsTo("PUT /quickassist/branding").map((c) => c.body)).toEqual([{ title: "Acme IT", message: "m" }]));
    expect(server.callsTo("POST /quickassist/branding/logo")).toHaveLength(0);
  });

  it("uploads a PNG or JPEG logo and says why it refuses another file", async () => {
    const user = userEvent.setup({ applyAccept: false });
    const server = installFakeApi(routes());
    renderApp("/settings?tab=general");
    const logo = await screen.findByLabelText("Logo");
    await user.upload(logo, new File(["GIF89a"], "logo.gif", { type: "image/gif" }));
    expect(await screen.findByText("Choose a PNG or JPEG picture.")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Save splash" })).toBeDisabled();
    await user.upload(logo, new File([new Uint8Array(2 * 1024 * 1024 + 1)], "big.png", { type: "image/png" }));
    expect(await screen.findByText("The file is larger than 2 MB.")).toBeInTheDocument();
    await user.upload(logo, new File(["\u0089PNG"], "logo.png", { type: "image/png" }));
    expect(screen.queryByText("The file is larger than 2 MB.")).not.toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Save splash" }));
    await waitFor(() => expect(server.callsTo("POST /quickassist/branding/logo")).toHaveLength(1));
    expect(server.callsTo("PUT /quickassist/branding")).toHaveLength(0);
  });

  it("saves the theme, accent colour and overlay bar text (ADR-0145)", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ title: "", message: "", hasLogo: false, theme: "dark", accent: "", banner: "" }));
    renderApp("/settings?tab=general");
    await screen.findByLabelText("App theme");
    const card = within(screen.getByRole("region", { name: "Quick Assist splash" }));
    await user.selectOptions(card.getByLabelText("App theme"), "light");
    await user.type(card.getByLabelText("Accent colour"), "#ff8800");
    await user.type(card.getByLabelText("Overlay bar text"), "Connected with %user%");
    // The overlay preview fills the variable in with a sample value.
    expect(card.getByTestId("banner-preview")).toHaveTextContent("Connected with jsmith");
    await user.click(card.getByRole("button", { name: "Save splash" }));
    await waitFor(() =>
      expect(server.callsTo("PUT /quickassist/branding").map((c) => c.body)).toEqual([{ theme: "light", accent: "#ff8800", banner: "Connected with %user%" }]),
    );
  });

  it("refuses an accent that is not a hex colour and an overlay bar over the limit", async () => {
    const user = userEvent.setup();
    installFakeApi(routes({ title: "", message: "", hasLogo: false }));
    renderApp("/settings?tab=general");
    await screen.findByLabelText("Accent colour");
    const card = within(screen.getByRole("region", { name: "Quick Assist splash" }));
    await user.type(card.getByLabelText("Accent colour"), "blue");
    expect(card.getByText(/Use a hex colour/)).toBeInTheDocument();
    expect(card.getByRole("button", { name: "Save splash" })).toBeDisabled();
  });

  it("removes the logo and resets everything after a confirmation", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ title: "Acme IT", message: "", hasLogo: true, logoSha256: "ab" }));
    renderApp("/settings?tab=general");
    await screen.findByLabelText("Title or company name");
    await user.click(await screen.findByRole("button", { name: "Remove logo" }));
    await waitFor(() => expect(server.callsTo("DELETE /quickassist/branding/logo")).toHaveLength(1));
    await user.click(screen.getByRole("button", { name: "Reset to default" }));
    expect(server.callsTo("DELETE /quickassist/branding")).toHaveLength(0); // asked first
    await user.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Reset" }));
    await waitFor(() => expect(server.callsTo("DELETE /quickassist/branding")).toHaveLength(1));
  });
});
