import { describe, expect, it, vi } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { QuickAssistLink, QuickAssistSession } from "../../api/types";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const TECH = sessionView({
  isSuperAdmin: false,
  permissions: ["org.view", "site.view", "device.view", "quickassist.view", "quickassist.link.create", "quickassist.session", "quickassist.install"],
});
const ACME = org("o1", "Acme");

const request: QuickAssistSession = {
  id: "s1", linkId: "l1", linkName: "Support for Contoso", organizationId: "o1", deviceId: "d1", deviceName: "FRONT-DESK", platform: "linux",
  state: "requested", elevated: false, test: true, requestedAt: "2026-11-26T10:00:00Z", acceptedBy: null, acceptedAt: null, endedAt: null,
  endReason: "", lastSeenAt: "2026-11-26T10:00:00Z", cleanup: "none", sourceIp: "203.0.113.5", disconnected: false,
  expiresAt: "2099-01-01T00:00:00Z", extended: false, lastActivityAt: "2026-11-26T10:00:00Z",
};

const routes = (sessions: QuickAssistSession[], extra = {}) => ({
  ...baseRoutes(TECH),
  "GET /organizations/:id/quickassist/engine": ok({ engine: "" }),
  "GET /organizations": ok({ items: [ACME] }),
  "GET /quickassist/settings": ok({ mode: "own_test", defaultLifeMinutes: 1440 }),
  "GET /quickassist/waiting": ok({ waiting: sessions.filter((s) => s.state === "requested").length }),
  "GET /organizations/:id/quickassist/sessions": ok({ sessions }),
  "GET /quickassist/requests": ok({ sessions: [] }),
  ...extra,
});

describe("Quick Assist", () => {
  it("shows the request, with a badge on the section, and never a code", async () => {
    installFakeApi(routes([request]));
    renderApp("/quickassist");
    const row = (await screen.findByText("FRONT-DESK")).closest("tr")!;
    expect(within(row).getByText(/Not elevated: screen and inventory only/)).toBeInTheDocument();
    expect(document.body).not.toHaveTextContent(/session code: \d/i);
    expect(await screen.findByLabelText("1 waiting")).toBeInTheDocument();
  });

  it("lists a public-page request in its own org-less Requests group, with the caller's identity, and accepts it", async () => {
    const user = userEvent.setup();
    const fromPortal = {
      ...request,
      id: "p1",
      organizationId: "",
      deviceName: "DANA-LAPTOP",
      requester: { first: "Dana", last: "Prentice" },
    };
    const server = installFakeApi(
      routes([], {
        "GET /quickassist/requests": ok({ sessions: [fromPortal] }),
        "POST /quickassist/sessions/:id/accept": ok({ ...fromPortal, state: "active" }),
      }),
    );
    renderApp("/quickassist");
    const group = await screen.findByLabelText("Instant Support requests");
    const row = within(group).getByText("Dana Prentice").closest("tr")!;
    expect(within(row).getByText("DANA-LAPTOP")).toBeInTheDocument();
    // No per-organization column in the org-less group.
    expect(within(group).queryByText("Acme")).not.toBeInTheDocument();
    await user.click(within(row).getByRole("button", { name: /Accept/ }));
    const input = await screen.findByLabelText("Code from the user's screen");
    const dialog = screen.getByRole("dialog");
    expect(within(dialog).getByTestId("requester")).toHaveTextContent("Dana Prentice");
    await user.type(input, "123456");
    await user.click(within(dialog).getByRole("button", { name: "Accept" }));
    await waitFor(() => expect(server.callsTo("POST /quickassist/sessions/:id/accept").map((c) => c.body)).toEqual([{ code: "123456" }]));
  });

  it("does not show the Requests group when there are no public-page requests", async () => {
    installFakeApi(routes([request]));
    renderApp("/quickassist");
    await screen.findByText("FRONT-DESK");
    expect(screen.queryByLabelText("Instant Support requests")).not.toBeInTheDocument();
  });

  it("accepts by typing the six digits, and says what is wrong when they are not", async () => {
    const user = userEvent.setup();
    let tries = 0;
    const server = installFakeApi(
      routes([request], {
        "POST /quickassist/sessions/:id/accept": () => (++tries === 1 ? fail(422, "wrong_code", "That is not the code on the user's screen. Tries left: 2.") : ok({ ...request, state: "active" })),
      }),
    );
    renderApp("/quickassist");
    await user.click(await screen.findByRole("button", { name: /Accept/ }));
    const input = await screen.findByLabelText("Code from the user's screen");
    const dialog = screen.getByRole("dialog");
    const submit = within(dialog).getByRole("button", { name: "Accept" });
    expect(submit).toBeDisabled();
    await user.type(input, "12ab345678");
    expect(input).toHaveValue("123456");
    await user.click(submit);
    expect(await screen.findByText(/Tries left: 2/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Accept" }));
    await waitFor(() => expect(screen.queryByLabelText("Code from the user's screen")).not.toBeInTheDocument());
    expect(server.callsTo("POST /quickassist/sessions/:id/accept").map((c) => c.body)).toEqual([{ code: "123456" }, { code: "123456" }]);
  });

  it("declines a request", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes([request], { "POST /quickassist/sessions/:id/decline": noContent }));
    renderApp("/quickassist");
    await user.click(await screen.findByRole("button", { name: /Decline/ }));
    await waitFor(() => expect(server.callsTo("POST /quickassist/sessions/:id/decline")).toHaveLength(1));
  });

  it("lists active sessions with End, and ended ones with the cleanup result", async () => {
    const active = { ...request, state: "active" as const, acceptedBy: "u-alex", elevated: true };
    const ended = { ...request, id: "s2", state: "ended" as const, endReason: "technician", cleanup: "verified" as const, endedAt: "2026-11-26T11:00:00Z" };
    const user = userEvent.setup();
    const server = installFakeApi(routes([active], { "POST /quickassist/sessions/:id/end": noContent, "POST /quickassist/sessions/:id/install": noContent }));
    renderApp("/quickassist?view=active");
    expect(await screen.findByText(/You hold it/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "End session" }));
    await waitFor(() => expect(server.callsTo("POST /quickassist/sessions/:id/end")).toHaveLength(1));
    await user.click(screen.getByRole("button", { name: "Install agent" }));
    await waitFor(() => expect(server.callsTo("POST /quickassist/sessions/:id/install")).toHaveLength(1));

    installFakeApi(routes([ended]));
    renderApp("/quickassist?view=ended");
    expect(await screen.findByText(/Ended by the technician\. Cleaned up, verified\./)).toBeInTheDocument();
  });

  it("shows the start's step times and the cleanup state in a session's details", async () => {
    const user = userEvent.setup();
    const ended = {
      ...request, state: "ended" as const, endReason: "user", cleanup: "none" as const, endedAt: "2026-11-26T10:05:00Z", acceptedAt: "2026-11-26T10:00:10Z",
      steps: { enrolled: "2026-11-26T10:00:00Z", accepted: "2026-11-26T10:00:10Z", runnerTold: "2026-11-26T10:00:11.5Z", nodeOnline: "2026-11-26T10:00:15Z" },
    };
    installFakeApi(routes([ended]));
    renderApp("/quickassist?view=ended");
    expect(await screen.findByText(/Ended by the user\. Cleaning up on the computer\./)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Details" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText("Technician accepted").closest("tr")).toHaveTextContent("10.0 s");
    expect(within(dialog).getByText("Computer online for remote control").closest("tr")).toHaveTextContent("5.0 s");
    expect(within(dialog).getByText("Remote-control program started").closest("tr")).toHaveTextContent("—");
    expect(within(dialog).getByText(/The server cannot see it/)).toBeInTheDocument();
  });

  const RDP = { "GET /auth/session": ok(sessionView({ isSuperAdmin: false, permissions: [...TECH.permissions, "device.remote_desktop"] })) };

  it("offers Connect to the holder once the computer is online, and reports that it was shown", async () => {
    const active = { ...request, state: "active" as const, engine: "meshagent" as const, acceptedBy: "u-alex", steps: { nodeOnline: "2026-11-26T10:00:15Z" } };
    const server = installFakeApi(routes([active], { ...RDP, "POST /quickassist/sessions/:id/ready-shown": noContent }));
    renderApp("/quickassist?view=active");
    expect(await screen.findByRole("link", { name: "Connect" })).toHaveAttribute("href", "/devices/d1/remote/desktop");
    expect(screen.getByText(/Remote control is ready/)).toBeInTheDocument();
    await waitFor(() => expect(server.callsTo("POST /quickassist/sessions/:id/ready-shown")).toHaveLength(1));
  });

  it("has no Connect while the computer is not online yet", async () => {
    installFakeApi(routes([{ ...request, state: "active", engine: "meshagent", acceptedBy: "u-alex", steps: {} }], RDP));
    renderApp("/quickassist?view=active");
    expect(await screen.findByText(/Getting remote control ready/)).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "Connect" })).not.toBeInTheDocument();
  });

  it("says on an active session's row that its MeshAgent disconnected", async () => {
    installFakeApi(routes([{ ...request, state: "active", acceptedBy: "u2", meshDisconnected: true }]));
    renderApp("/quickassist");
    const row = (await screen.findByText("FRONT-DESK")).closest("tr")!;
    expect(within(row).getByText(/Remote tools disconnected/)).toBeInTheDocument();
  });

  it("says plainly that a session cannot click UAC prompts or the lock screen, on the active list and in a running session's details", async () => {
    const user = userEvent.setup();
    installFakeApi(routes([{ ...request, state: "active", acceptedBy: "u2" }]));
    renderApp("/quickassist?view=active");
    expect(await screen.findByTestId("uac-note")).toHaveTextContent(/cannot click Windows UAC prompts or the lock screen.*ask the user to click it/);
    await user.click(await screen.findByRole("button", { name: "Details" }));
    expect(within(await screen.findByRole("dialog")).getByText(/cannot click Windows UAC prompts/)).toBeInTheDocument();
  });

  it("does not say it on the requests or ended lists", async () => {
    installFakeApi(routes([request]));
    renderApp("/quickassist");
    await screen.findByText("FRONT-DESK");
    expect(screen.queryByTestId("uac-note")).not.toBeInTheDocument();
  });

  it("offers Extend only near the end of a session, once", async () => {
    const user = userEvent.setup();
    const soon = new Date(Date.now() + 10 * 60 * 1000).toISOString();
    const far = { ...request, state: "active" as const, acceptedBy: "u-alex" };
    const near = { ...far, id: "s3", deviceName: "NEAR-END", expiresAt: soon };
    const done = { ...far, id: "s4", deviceName: "EXTENDED", expiresAt: soon, extended: true };
    const server = installFakeApi(routes([far, near, done], { "POST /quickassist/sessions/:id/extend": ok({ ...near, extended: true }) }));
    renderApp("/quickassist?view=active");
    const nearRow = (await screen.findByText("NEAR-END")).closest("tr")!;
    expect(within((await screen.findByText("FRONT-DESK")).closest("tr")!).queryByRole("button", { name: /Extend/ })).not.toBeInTheDocument();
    expect(within(screen.getByText("EXTENDED").closest("tr")!).getByRole("button", { name: "Extended" })).toBeDisabled();
    await user.click(within(nearRow).getByRole("button", { name: "Extend" }));
    await waitFor(() => expect(server.callsTo("POST /quickassist/sessions/:id/extend")).toHaveLength(1));
  });

  it("badges a stale permanent link", async () => {
    const link: QuickAssistLink = {
      id: "l8", organizationId: "o1", siteId: null, kind: "permanent", name: "Help desk", note: "", state: "active", paused: false, test: false,
      expiresAt: null, createdAt: "2026-01-01T10:00:00Z", usedAt: null, lastUsedAt: "2026-02-01T10:00:00Z", downloadCount: 3, stale: true, engine: null,
    };
    installFakeApi(routes([], { "GET /organizations/:id/quickassist/links": ok({ links: [link] }) }));
    renderApp("/quickassist?view=links");
    expect(await screen.findByText("Stale")).toBeInTheDocument();
  });

  it("makes a one-time link with one click and shows it once", async () => {
    const user = userEvent.setup();
    const link: QuickAssistLink = {
      id: "l9", organizationId: "o1", siteId: null, kind: "one_time", name: "Help", note: "", state: "active", paused: false, test: true,
      expiresAt: "2026-11-27T10:00:00Z", createdAt: "2026-11-26T10:00:00Z", usedAt: null, lastUsedAt: null, downloadCount: 0, stale: false,
    };
    const server = installFakeApi(
      routes([], {
        "GET /organizations/:id/quickassist/links": ok({ links: [] }),
        "GET /quickassist/settings": ok({ mode: "own_test" }),
        "POST /organizations/:id/quickassist/links": { status: 201, body: { link, token: "qal_secret", path: "/qa/qal_secret" } },
      }),
    );
    renderApp("/quickassist");
    // One click, no name asked for, and the link is shown with its expiry.
    await user.click(await screen.findByRole("button", { name: "New link" }));
    expect(await screen.findByLabelText("Link")).toHaveValue(`${window.location.origin}/qa/qal_secret`);
    expect(screen.getByText(/Works once, until/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /Copy/ })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "New permanent link" })).not.toBeInTheDocument();
    expect(server.callsTo("POST /organizations/:id/quickassist/links").map((c) => c.body)).toEqual([{ kind: "one_time" }]);
  });

  it("lets a link choose its engine, and says nothing when it uses the default", async () => {
    const user = userEvent.setup();
    const link = { id: "l9", organizationId: "o1", siteId: null, kind: "one_time", name: "Help", note: "", state: "active", paused: false, test: true, expiresAt: "2026-11-27T10:00:00Z", createdAt: "2026-11-26T10:00:00Z", usedAt: null, lastUsedAt: null, downloadCount: 0, stale: false, engine: "direct" };
    const server = installFakeApi(
      routes([], {
        "GET /quickassist/settings": ok({ mode: "own_test" }),
        "POST /organizations/:id/quickassist/links": { status: 201, body: { link, token: "qal_secret", path: "/qa/qal_secret" } },
      }),
    );
    renderApp("/quickassist");
    await user.selectOptions(await screen.findByLabelText("Remote engine"), "direct");
    await user.click(screen.getByRole("button", { name: "New link" }));
    await screen.findByLabelText("Link");
    expect(server.callsTo("POST /organizations/:id/quickassist/links").map((c) => c.body)).toEqual([{ kind: "one_time", engine: "direct" }]);
  });

  it("shows the organization's engine to a technician, who cannot change it", async () => {
    installFakeApi(routes([], { "GET /organizations/:id/quickassist/links": ok({ links: [] }), "GET /organizations/:id/quickassist/engine": ok({ engine: "direct" }) }));
    renderApp("/quickassist?view=links");
    const select = await screen.findByLabelText("Default engine");
    await waitFor(() => expect(select).toHaveValue("direct"));
    expect(select).toBeDisabled();
    expect(screen.getByText(/Only an organization administrator changes this/)).toBeInTheDocument();
  });

  it("lets an organization administrator change the organization's engine", async () => {
    const user = userEvent.setup();
    const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "quickassist.view", "quickassist.link.create", "quickassist.session", "quickassist.engine.select"] });
    const server = installFakeApi({
      ...routes([], { "GET /organizations/:id/quickassist/links": ok({ links: [] }), "PUT /organizations/:id/quickassist/engine": ok({ engine: "direct" }) }),
      ...baseRoutes(ADMIN),
      "GET /organizations": ok({ items: [ACME] }),
      "GET /quickassist/settings": ok({ mode: "own_test", defaultLifeMinutes: 1440 }),
      "GET /quickassist/waiting": ok({ waiting: 0 }),
      "GET /organizations/:id/quickassist/links": ok({ links: [] }),
      "GET /organizations/:id/quickassist/engine": ok({ engine: "" }),
      "PUT /organizations/:id/quickassist/engine": ok({ engine: "direct" }),
    });
    renderApp("/quickassist?view=links");
    const select = await screen.findByLabelText("Default engine");
    await waitFor(() => expect(select).toBeEnabled());
    await user.selectOptions(select, "direct");
    await waitFor(() => expect(server.callsTo("PUT /organizations/:id/quickassist/engine").map((c) => c.body)).toEqual([{ engine: "direct" }]));
  });

  it("issues a code for the caller to type when the technician gives the code (ADR-0145 C)", async () => {
    const user = userEvent.setup();
    const fromPortal = { ...request, id: "c1", organizationId: "", deviceName: "DANA-LAPTOP", codeFromTech: true, requester: { first: "Dana", last: "Prentice" } };
    const server = installFakeApi(
      routes([], {
        "GET /quickassist/requests": ok({ sessions: [fromPortal] }),
        "POST /quickassist/sessions/:id/issue-code": ok({ ...fromPortal, code: "246813" }),
      }),
    );
    renderApp("/quickassist");
    const group = await screen.findByLabelText("Instant Support requests");
    await user.click(within(group).getByRole("button", { name: /Accept/ }));
    const dialog = await screen.findByRole("dialog");
    // No typed-code field in this mode: the technician issues the code instead.
    expect(within(dialog).queryByLabelText("Code from the user's screen")).not.toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Issue a code" }));
    expect(await within(dialog).findByTestId("issued-code")).toHaveTextContent("246813");
    await user.click(within(dialog).getByRole("button", { name: "Show a new code" }));
    await waitFor(() => expect(server.callsTo("POST /quickassist/sessions/:id/issue-code")).toHaveLength(2));
  });

  it("opens a Direct session's screen in a window, and in a new tab from the caret (ADR-0145 B1)", async () => {
    const user = userEvent.setup();
    const active = { ...request, state: "active" as const, engine: "direct" as const, acceptedBy: "u-alex", deviceName: "FRONT-DESK" };
    installFakeApi(routes([active]));
    const open = vi.fn().mockReturnValue({ focus: vi.fn() } as unknown as Window);
    vi.stubGlobal("open", open);
    renderApp("/quickassist?view=active");
    await user.click(await screen.findByRole("button", { name: "View screen" }));
    expect(String(open.mock.calls[0]?.[0])).toMatch(/\/quickassist\/sessions\/s1\/screen\?name=FRONT-DESK/);
    await user.click(screen.getByRole("button", { name: "Open the screen in a new tab" }));
    expect(open).toHaveBeenLastCalledWith(expect.stringMatching(/\/quickassist\/sessions\/s1\/screen/), "_blank");
  });

  it("is not in the menu without the permission", async () => {
    installFakeApi({ ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view"] })), "GET /organizations": ok({ items: [ACME] }) });
    renderApp("/quickassist");
    expect(await screen.findByText("Not available to your role")).toBeInTheDocument();
  });
});
