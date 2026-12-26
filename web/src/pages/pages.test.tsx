import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView, type FakeRequest } from "../test/fakeApi";
import { auditEntry, group, org, person, ROLES, sessionItem, site } from "../test/fixtures";
import { renderApp } from "../test/render";

const location = () => screen.getByTestId("location").textContent;
const dialog = (name: string) => screen.findByRole("dialog", { name });

const ORGS = [org("o1", "Northwind Traders", { siteCount: 2 }), org("o2", "Contoso Dental Group", { primaryContact: { name: "Dana Doe", email: "dana@contoso.example", phone: "555 0100" } }), org("o3", "Fabrikam Logistics")];

/** Detail endpoints that row hover/focus prefetches; any org or site id resolves. */
const detailRoutes = {
  "GET /organizations/:id": (r: FakeRequest) => ok(ORGS.find((o) => o.id === r.params.id) ?? org(r.params.id ?? "", "New org")),
  "GET /organizations/:id/sites": ok({ items: [] }),
  "GET /sites/:id": (r: FakeRequest) => ok(site(r.params.id ?? "", "o1", "Head office")),
  "GET /sites/:id/device-groups": ok({ items: [] }),
  "GET /users/:id": (r: FakeRequest) => ok(person(r.params.id ?? "", "Sam Okafor", "sam@example.com")),
};

describe("organizations", () => {
  it("filters the list as you type and keeps the query in the URL", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...baseRoutes(sessionView()), "GET /organizations": ok({ items: ORGS }), ...detailRoutes });
    renderApp("/organizations");
    expect(await screen.findByRole("link", { name: "Northwind Traders" })).toBeInTheDocument();
    await user.type(screen.getByLabelText("Search"), "dental");
    expect(screen.queryByRole("link", { name: "Northwind Traders" })).not.toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Contoso Dental Group" })).toBeInTheDocument();
    expect(screen.getByText("1 of 3 organizations")).toBeInTheDocument();
    expect(location()).toBe("/organizations?q=dental");

    await user.clear(screen.getByLabelText("Search"));
    await user.type(screen.getByLabelText("Search"), "zzz");
    expect(screen.getByText("No organizations match your search")).toBeInTheDocument();
  });

  it("moves between rows with j and k", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...baseRoutes(sessionView()), "GET /organizations": ok({ items: ORGS }), ...detailRoutes });
    renderApp("/organizations");
    await screen.findByRole("link", { name: "Northwind Traders" });
    await user.keyboard("j");
    expect(screen.getByRole("link", { name: "Northwind Traders" })).toHaveFocus();
    await user.keyboard("jj");
    expect(screen.getByRole("link", { name: "Fabrikam Logistics" })).toHaveFocus();
    await user.keyboard("j");
    expect(screen.getByRole("link", { name: "Fabrikam Logistics" })).toHaveFocus();
    await user.keyboard("k");
    expect(screen.getByRole("link", { name: "Contoso Dental Group" })).toHaveFocus();
    // Focus warms the detail view so Enter opens it without a spinner.
    await waitFor(() => expect(server.callsTo("GET /organizations/:id").map((c) => c.params.id)).toContain("o2"));
    await user.keyboard("{Enter}");
    expect(await screen.findByRole("heading", { name: "Contoso Dental Group" })).toBeInTheDocument();
    expect(location()).toBe("/organizations/o2");
  });

  it("creates an organization and opens it", async () => {
    const user = userEvent.setup();
    let created = false;
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /organizations": () => ok({ items: created ? [...ORGS, org("o9", "Tailspin Toys")] : ORGS }),
      "POST /organizations": (r) => {
        const body = r.body as { name: string };
        if (body.name === "Northwind Traders") return fail(409, "conflict", "That name is already used.", { name: "Another organization already has this name." });
        created = true;
        return { status: 201, body: org("o9", body.name) };
      },
      "GET /sites": ok({ items: [] }),
      "GET /audit": ok({ items: [] }),
      ...detailRoutes,
    });
    renderApp("/organizations");
    await user.click(await screen.findByRole("button", { name: "New organization" }));
    const form = await dialog("New organization");
    expect(location()).toBe("/organizations?new=1");

    await user.type(within(form).getByLabelText(/^Name/), "Northwind Traders");
    await user.click(within(form).getByRole("button", { name: "Create organization" }));
    expect(await within(form).findByText("Another organization already has this name.")).toBeInTheDocument();

    await user.clear(within(form).getByLabelText(/^Name/));
    await user.type(within(form).getByLabelText(/^Name/), "  Tailspin Toys ");
    expect(within(form).queryByLabelText(/^Notes/)).not.toBeInTheDocument();
    // The browser's time zone to start with; patching's reports use it.
    await user.clear(within(form).getByLabelText(/^Time zone/));
    await user.type(within(form).getByLabelText(/^Time zone/), "Europe/London");
    await user.click(within(form).getByRole("button", { name: "Create organization" }));
    expect(await screen.findByText("Organization “Tailspin Toys” created.")).toBeInTheDocument();
    await waitFor(() => expect(location()).toBe("/organizations/o9"));
    expect(server.call("POST /organizations", 1).body).toEqual({ name: "Tailspin Toys", timezone: "Europe/London" });
  });

  it("does not offer creation to people without org.create", async () => {
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view"] })),
      "GET /organizations": ok({ items: [] }),
    });
    renderApp("/organizations?new=1");
    expect(await screen.findByText(/You have not been given access to any organization yet/)).toBeInTheDocument();
    expect(within(screen.getByRole("main")).queryByRole("button", { name: /organization/ })).not.toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "New organization" })).not.toBeInTheDocument();
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  });

  it("deletes an organization only after its name is typed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /organizations/:id": ok(ORGS[2]),
      "GET /organizations/:id/sites": ok({ items: [] }),
      "DELETE /organizations/:id": noContent,
      "GET /organizations": ok({ items: ORGS.slice(0, 2) }),
    });
    renderApp("/organizations/o3");
    await user.click(await screen.findByRole("button", { name: "Delete" }));
    const confirm = await dialog("Delete organization");
    const submit = within(confirm).getByRole("button", { name: "Delete organization" });
    expect(submit).toBeDisabled();
    await user.type(within(confirm).getByLabelText(/Type .* to confirm/), "Fabrikam");
    expect(submit).toBeDisabled();
    await user.type(within(confirm).getByLabelText(/Type .* to confirm/), " Logistics");
    await user.click(submit);
    await waitFor(() => expect(location()).toBe("/organizations"));
    expect(server.callsTo("DELETE /organizations/:id")).toHaveLength(1);
    expect(await screen.findByText("Organization “Fabrikam Logistics” deleted.")).toBeInTheDocument();
  });

  it("edits the time zone but not the name for an organization's own administrator", async () => {
    const user = userEvent.setup();
    const mine = org("o1", "Northwind Traders", { canRename: false });
    const server = installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "org.manage", "site.view"] })),
      ...detailRoutes,
      "GET /organizations/:id": ok(mine),
      "PUT /organizations/:id": (r) => ok({ ...mine, ...(r.body as object) }),
      "GET /organizations": ok({ items: [mine] }),
      "GET /sites": ok({ items: [] }),
      "GET /audit": ok({ items: [] }),
      "GET /wallpaper/organizations/:id": ok({ design: "House brand", show: false }),
    });
    renderApp("/organizations/o1");
    await user.click(await screen.findByRole("button", { name: "Edit" }));
    const form = await dialog("Edit organization");
    // ADR-0142: only the name of the organization's own design, read only.
    expect(await within(form).findByText("Session wallpaper: House brand")).toBeInTheDocument();
    expect(within(form).getByText("Not shown during remote sessions.")).toBeInTheDocument();
    expect(within(form).queryByRole("checkbox", { name: /remote sessions/ })).not.toBeInTheDocument();
    expect(within(form).queryByRole("link")).not.toBeInTheDocument();
    expect(within(form).getByLabelText(/^Name/)).toBeDisabled();
    expect(within(form).getByText("Only a Super Administrator can rename an organization.")).toBeInTheDocument();
    await user.clear(within(form).getByLabelText(/^Time zone/));
    await user.type(within(form).getByLabelText(/^Time zone/), "Europe/Rome");
    await user.click(within(form).getByRole("button", { name: "Save changes" }));
    expect(await screen.findByText("Organization updated.")).toBeInTheDocument();
    expect(server.call("PUT /organizations/:id", 0).body).toEqual({ name: "Northwind Traders", timezone: "Europe/Rome", autoRepair: true, hypervAllowUnencryptedReplica: false });
  });

  it("turns automatic repairs off for an organization", async () => {
    const user = userEvent.setup();
    const mine = org("o1", "Northwind Traders");
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      ...detailRoutes,
      "GET /organizations/:id": ok(mine),
      "PUT /organizations/:id": (r) => ok({ ...mine, ...(r.body as object) }),
      "GET /organizations": ok({ items: [mine] }),
      "GET /sites": ok({ items: [] }),
      "GET /audit": ok({ items: [] }),
    });
    renderApp("/organizations/o1");
    await user.click(await screen.findByRole("button", { name: "Edit" }));
    const form = await dialog("Edit organization");
    const box = within(form).getByRole("checkbox", { name: /Repair agents automatically/ });
    expect(box).toBeChecked();
    await user.click(box);
    await user.click(within(form).getByRole("button", { name: "Save changes" }));
    expect(await screen.findByText("Organization updated.")).toBeInTheDocument();
    expect(server.call("PUT /organizations/:id", 0).body).toMatchObject({ autoRepair: false });
  });

  it("turns the session wallpaper off for an organization", async () => {
    const user = userEvent.setup();
    const mine = org("o1", "Northwind Traders");
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      ...detailRoutes,
      "GET /organizations/:id": ok(mine),
      "PUT /organizations/:id": (r) => ok({ ...mine, ...(r.body as object) }),
      "GET /organizations": ok({ items: [mine] }),
      "GET /sites": ok({ items: [] }),
      "GET /audit": ok({ items: [] }),
    });
    renderApp("/organizations/o1");
    await user.click(await screen.findByRole("button", { name: "Edit" }));
    const form = await dialog("Edit organization");
    const box = within(form).getByRole("checkbox", { name: /Show device details on the desktop during remote sessions/ });
    expect(box).toBeChecked();
    await user.click(box);
    await user.click(within(form).getByRole("button", { name: "Save changes" }));
    expect(await screen.findByText("Organization updated.")).toBeInTheDocument();
    expect(server.call("PUT /organizations/:id", 0).body).toMatchObject({ sessionWallpaper: false, autoRepair: true });
  });

  it("allows unencrypted Hyper-V replica for an organization, off until it is asked for", async () => {
    const user = userEvent.setup();
    const mine = org("o1", "Northwind Traders");
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      ...detailRoutes,
      "GET /organizations/:id": ok(mine),
      "PUT /organizations/:id": (r) => ok({ ...mine, ...(r.body as object) }),
      "GET /organizations": ok({ items: [mine] }),
      "GET /sites": ok({ items: [] }),
      "GET /audit": ok({ items: [] }),
    });
    renderApp("/organizations/o1");
    await user.click(await screen.findByRole("button", { name: "Edit" }));
    const form = await dialog("Edit organization");
    const box = within(form).getByRole("checkbox", { name: /Allow unencrypted Hyper-V replica and migration traffic/ });
    expect(box).not.toBeChecked();
    expect(within(form).getByText(/neither is encrypted on the network/)).toBeInTheDocument();
    await user.click(box);
    await user.click(within(form).getByRole("button", { name: "Save changes" }));
    expect(await screen.findByText("Organization updated.")).toBeInTheDocument();
    expect(server.call("PUT /organizations/:id", 0).body).toMatchObject({ hypervAllowUnencryptedReplica: true });
  });

  it("explains why a non-empty organization cannot be deleted", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...baseRoutes(sessionView()),
      ...detailRoutes,
      "GET /organizations/:id": ok(ORGS[0]),
      "GET /organizations/:id/sites": ok({ items: [site("s1", "o1", "Head office")] }),
      "DELETE /organizations/:id": fail(409, "organization_not_empty", "Delete the organization's sites first."),
    });
    renderApp("/organizations/o1");
    await user.click(await screen.findByRole("button", { name: "Delete" }));
    const confirm = await dialog("Delete organization");
    await user.type(within(confirm).getByLabelText(/Type .* to confirm/), "Northwind Traders");
    await user.click(within(confirm).getByRole("button", { name: "Delete organization" }));
    expect(await within(confirm).findByText("Delete the organization's sites first.")).toBeInTheDocument();
    expect(location()).toBe("/organizations/o1");
  });
});

describe("sites and device groups", () => {
  it("adds a device group to a site", async () => {
    const user = userEvent.setup();
    let groups = [group("g1", "s1", "Servers")];
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /sites/:id": ok(site("s1", "o1", "Head office", { deviceGroupCount: 1 })),
      "GET /organizations/:id": ok(ORGS[0]),
      "GET /sites/:id/device-groups": () => ok({ items: groups }),
      "POST /sites/:id/device-groups": (r) => {
        const g = group("g2", "s1", (r.body as { name: string }).name);
        groups = [...groups, g];
        return { status: 201, body: g };
      },
    });
    renderApp("/sites/s1");
    expect(await screen.findByRole("heading", { name: "Head office" })).toBeInTheDocument();
    // Breadcrumb and details both lead back to the organization.
    for (const link of screen.getAllByRole("link", { name: "Northwind Traders" })) expect(link).toHaveAttribute("href", "/organizations/o1");
    await user.click(screen.getByRole("button", { name: "Add device group" }));
    const form = await dialog("New device group");
    await user.type(within(form).getByLabelText(/^Name/), "Workstations");
    await user.click(within(form).getByRole("button", { name: "Create device group" }));
    expect(await screen.findByRole("cell", { name: "Workstations" })).toBeInTheDocument();
    expect(server.call("POST /sites/:id/device-groups").body).toEqual({ name: "Workstations", description: "" });
  });
});

describe("users and invitations", () => {
  const routes = {
    ...baseRoutes(sessionView()),
    // A mail server is set up; the test for none overrides this.
    "GET /auth/options": ok({ passwordResetAvailable: true, mfaRequired: true, passwordMinLength: 12 }),
    "GET /users": ok({ items: [person("u-alex", "Alex Rivera", "alex@example.com", { isSelf: true }), person("u-sam", "Sam Okafor", "sam@example.com", { passwordSet: false, lastLoginAt: null })] }),
    "GET /organizations": ok({ items: ORGS }),
    "GET /roles": ok({ items: ROLES }),
    "GET /sites": (r: FakeRequest) => ok({ items: r.query.get("organizationId") === "o1" ? [site("s1", "o1", "Head office")] : [] }),
    "GET /audit": ok({ items: [] }),
    ...detailRoutes,
  };

  it("shows a one-time invitation link when the server cannot email it", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes,
      "POST /users": ok({ user: person("u-new", "Riley Chen", "riley@example.com"), link: "https://rmm.example.com/welcome#token=abc", emailed: false }),
    });
    renderApp("/settings");
    expect(await screen.findByRole("link", { name: "Sam Okafor" })).toBeInTheDocument();
    expect(screen.getByText("Invited")).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Invite user" }));
    const form = await dialog("Invite user");
    const send = within(form).getByRole("button", { name: "Send invitation" });
    await user.type(within(form).getByLabelText(/^Email/), "riley@example.com");
    await user.type(within(form).getByLabelText(/^Name/), "Riley Chen");
    expect(send).toBeDisabled();
    await user.selectOptions(within(form).getByLabelText("Role"), "technician");
    await user.selectOptions(within(form).getByLabelText("Organization"), "o1");
    await user.selectOptions(await within(form).findByLabelText("Site"), "s1");
    await user.click(send);

    const notice = await dialog("Copy the sign-up link");
    expect(within(notice).getByText("https://rmm.example.com/welcome#token=abc")).toBeInTheDocument();
    expect(within(notice).getByText(/shown only once/)).toBeInTheDocument();
    // Escape must not throw the link away before it is copied.
    expect(within(notice).queryByRole("button", { name: "Close" })).not.toBeInTheDocument();
    expect(server.call("POST /users").body).toEqual({
      email: "riley@example.com",
      displayName: "Riley Chen",
      assignments: [{ role: "technician", organizationId: "o1", siteId: "s1" }],
    });
    await user.click(within(notice).getByRole("button", { name: "Done" }));
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
  });

  it("says a link will be shown, and names the button so, when no mail server is set up", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes, "GET /auth/options": ok({ passwordResetAvailable: false, mfaRequired: true, passwordMinLength: 12 }) });
    renderApp("/settings?invite=1");
    const form = await dialog("Invite user");
    expect(await within(form).findByRole("button", { name: "Create user" })).toBeInTheDocument();
    expect(within(form).getByText(/No mail server is set up, so nothing is emailed. A sign-up link is shown next/)).toBeInTheDocument();
    expect(within(form).queryByRole("button", { name: "Send invitation" })).not.toBeInTheDocument();
    await user.click(within(form).getByRole("button", { name: "Cancel" }));
  });

  it("says the invitation is emailed when a mail server is set up", async () => {
    installFakeApi({ ...routes });
    renderApp("/settings?invite=1");
    const form = await dialog("Invite user");
    expect(await within(form).findByText(/The invitation is emailed to them/)).toBeInTheDocument();
    expect(within(form).getByRole("button", { name: "Send invitation" })).toBeInTheDocument();
  });

  it("sends the old filtered link to the organization's People tab, which lists that organization's people", async () => {
    const server = installFakeApi({ ...routes, "GET /organizations/:id": ok(org("o1", "Northwind Traders")) });
    renderApp("/settings?tab=users&organizationId=o1");
    expect(await screen.findByRole("tab", { name: "People" })).toHaveAttribute("aria-selected", "true");
    expect(await screen.findByRole("link", { name: "Sam Okafor" })).toBeInTheDocument();
    expect(server.callsTo("GET /users").every((c) => c.query.get("organizationId") === "o1")).toBe(true);
    // The scope is fixed: no organization filter.
    expect(screen.queryByLabelText("Organization")).not.toBeInTheDocument();
  });

  it("puts a server's assignment error on the row it belongs to", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...routes,
      "POST /users": fail(400, "validation_failed", "The request is invalid.", { "assignments.0": "You cannot grant a role above your own." }),
    });
    renderApp("/settings?invite=1");
    const form = await dialog("Invite user");
    await user.type(within(form).getByLabelText(/^Email/), "riley@example.com");
    await user.type(within(form).getByLabelText(/^Name/), "Riley Chen");
    await user.selectOptions(await within(form).findByLabelText("Role"), "org_admin");
    await user.selectOptions(within(form).getByLabelText("Organization"), "o2");
    await user.click(within(form).getByRole("button", { name: "Send invitation" }));
    expect(await within(form).findAllByText("You cannot grant a role above your own.")).toHaveLength(1);
  });

  it("says when the limits on account mail refuse an invitation", async () => {
    const user = userEvent.setup();
    const message = "You have emailed 60 invitations and password links in the last hour, the most one administrator may. Try again in 12 minutes.";
    installFakeApi({ ...routes, "POST /users": fail(429, "admin_mail_limited", message) });
    renderApp("/settings?invite=1");
    const form = await dialog("Invite user");
    await user.type(within(form).getByLabelText(/^Email/), "riley@example.com");
    await user.type(within(form).getByLabelText(/^Name/), "Riley Chen");
    await user.selectOptions(await within(form).findByLabelText("Role"), "technician");
    await user.selectOptions(within(form).getByLabelText("Organization"), "o1");
    await user.click(within(form).getByRole("button", { name: "Send invitation" }));
    expect(await within(form).findByText(message)).toBeInTheDocument();
  });

  it("shows the link, with the reason, when the organization's limit stops the email", async () => {
    const user = userEvent.setup();
    const reason =
      "This organization's accounts have been emailed 500 invitations and password links in the last 24 hours, the most one organization may; more can be emailed in 3 hours.";
    installFakeApi({
      ...routes,
      "POST /users": ok({
        user: person("u-new", "Riley Chen", "riley@example.com"),
        link: "https://rmm.example.com/welcome#token=abc",
        emailed: false,
        mailProblem: "not_sent",
        mailReason: reason,
      }),
    });
    renderApp("/settings?invite=1");
    const form = await dialog("Invite user");
    await user.type(within(form).getByLabelText(/^Email/), "riley@example.com");
    await user.type(within(form).getByLabelText(/^Name/), "Riley Chen");
    await user.selectOptions(await within(form).findByLabelText("Role"), "technician");
    await user.selectOptions(within(form).getByLabelText("Organization"), "o1");
    await user.click(within(form).getByRole("button", { name: "Send invitation" }));
    const notice = await dialog("Copy the sign-up link");
    expect(within(notice).getByText("https://rmm.example.com/welcome#token=abc")).toBeInTheDocument();
    expect(within(notice).getByText(/It was not emailed: This organization's accounts have been emailed 500 .* Send it to riley@example\.com yourself\./)).toBeInTheDocument();
  });

  it("offers super administrator only to super administrators", async () => {
    installFakeApi({
      ...routes,
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "user.view", "user.manage"] })),
    });
    renderApp("/settings?invite=1");
    const form = await dialog("Invite user");
    const role = await within(form).findByLabelText("Role");
    await waitFor(() => expect(within(role).getAllByRole("option").length).toBeGreaterThan(1));
    expect(within(role).queryByRole("option", { name: "Super Administrator" })).not.toBeInTheDocument();
  });
});

describe("user detail", () => {
  it("disables a user after confirmation", async () => {
    const user = userEvent.setup();
    let status: "active" | "disabled" = "active";
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /users/:id": () => ok(person("u-sam", "Sam Okafor", "sam@example.com", { status })),
      "POST /users/:id/disable": () => {
        status = "disabled";
        return ok(person("u-sam", "Sam Okafor", "sam@example.com", { status }));
      },
      "GET /roles": ok({ items: ROLES }),
      "GET /organizations": ok({ items: ORGS }),
      "GET /sites": ok({ items: [] }),
      "GET /users": ok({ items: [] }),
      "GET /audit": ok({ items: [] }),
    });
    renderApp("/users/u-sam");
    await user.click(await screen.findByRole("button", { name: "Disable" }));
    const confirm = await screen.findByRole("dialog");
    await user.click(within(confirm).getByRole("button", { name: /Disable/ }));
    expect(await screen.findByText("Sam Okafor is disabled and has been signed out.")).toBeInTheDocument();
    expect(await screen.findByRole("button", { name: "Enable" })).toBeInTheDocument();
    expect(server.callsTo("POST /users/:id/disable")).toHaveLength(1);
  });

  it("keeps people from managing their own account here", async () => {
    installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /users/:id": ok(person("u-alex", "Alex Rivera", "alex@example.com", { isSelf: true })),
      "GET /roles": ok({ items: ROLES }),
      "GET /organizations": ok({ items: ORGS }),
      "GET /sites": ok({ items: [] }),
    });
    renderApp("/users/u-alex");
    expect(await screen.findByText(/This is your account/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Disable" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Delete" })).not.toBeInTheDocument();
  });
});

describe("audit log", () => {
  it("filters by area and verifies the hash chain", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /audit": (r) =>
        ok({ items: r.query.get("action") === "user" ? [auditEntry(2, "user.invite")] : [auditEntry(1, "organization.create", { organizationId: "o1" }), auditEntry(2, "user.invite")] }),
      "GET /audit/verify": ok({ checked: 2, restores: [] }),
      "GET /organizations": ok({ items: ORGS }),
    });
    renderApp("/settings?tab=audit");
    expect(await screen.findByText("Created organization")).toBeInTheDocument();
    expect(screen.getByText("Created organization")).toHaveAttribute("title", "organization.create");
    expect(screen.getByRole("link", { name: "Northwind Traders" })).toHaveAttribute("href", "/organizations/o1");

    await user.selectOptions(screen.getByLabelText("Area"), "Users");
    await waitFor(() => expect(screen.queryByText("Created organization")).not.toBeInTheDocument());
    expect(location()).toBe("/settings?tab=audit&action=user");

    await user.click(screen.getByRole("button", { name: "Verify integrity" }));
    expect(await screen.findByText("Intact: 2 entries checked, none altered or removed.")).toBeInTheDocument();
    expect(server.call("GET /audit/verify").query.get("limit")).toBe("1000000");
  });

  it("shows people's actions unless another kind of actor is chosen", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /audit": ok({ items: [auditEntry(1, "user.login")] }),
      "GET /organizations": ok({ items: [] }),
    });
    const asked = () => server.callsTo("GET /audit").at(-1)?.query.get("actorType");
    renderApp("/settings?tab=audit");
    expect(await screen.findByText(/own automatic reads are under Who/)).toBeInTheDocument();
    expect(screen.getByLabelText("Who")).toHaveDisplayValue("People");
    expect(asked()).toBe("user");
    expect(screen.queryByRole("button", { name: "Clear filters" })).not.toBeInTheDocument();

    await user.selectOptions(screen.getByLabelText("Who"), "EasyRMM itself");
    await waitFor(() => expect(asked()).toBe("system"));
    expect(location()).toBe("/settings?tab=audit&who=system");
    expect(screen.queryByText(/own automatic reads are under Who/)).not.toBeInTheDocument();

    await user.selectOptions(screen.getByLabelText("Who"), "Agents");
    await waitFor(() => expect(asked()).toBe("agent"));
    await user.selectOptions(screen.getByLabelText("Who"), "Everyone");
    await waitFor(() => expect(asked()).toBeNull());
    expect(location()).toBe("/settings?tab=audit&who=all");

    await user.click(screen.getByRole("button", { name: "Clear filters" }));
    expect(location()).toBe("/settings?tab=audit");
    expect(screen.getByLabelText("Who")).toHaveDisplayValue("People");
  });

  it("names software actions and agent updates", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /audit": ok({
        items: [
          auditEntry(3, "device.software_action", {
            targetType: "device",
            targetId: "d1",
            details: { device: "DB-01", action: "uninstall", manager: "system", package: "jq", jobId: "j1" },
          }),
          auditEntry(2, "device.agent_update", { targetType: "device", targetId: "d1", details: { device: "DB-01" } }),
          auditEntry(1, "agent_updates.update", { targetType: "settings", targetId: "" }),
        ],
      }),
      "GET /organizations": ok({ items: ORGS }),
    });
    renderApp("/settings?tab=audit");
    expect(await screen.findByText("Software action")).toBeInTheDocument();
    expect(screen.getByText("Uninstall jq on DB-01")).toBeInTheDocument();
    expect(screen.getByText("Updated agent")).toBeInTheDocument();
    expect(screen.getByText("Changed agent update settings")).toBeInTheDocument();
    await user.selectOptions(screen.getByLabelText("Area"), "Agent updates");
    await waitFor(() => expect(server.callsTo("GET /audit").at(-1)?.query.get("action")).toBe("agent_updates"));
  });

  it("says where the chain breaks", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /audit": ok({ items: [auditEntry(1, "user.login")] }),
      "GET /audit/verify": ok({ checked: 40, firstBadId: 17, restores: [] }),
      "GET /organizations": ok({ items: [] }),
    });
    renderApp("/settings?tab=audit");
    await user.click(await screen.findByRole("button", { name: "Verify integrity" }));
    expect(await screen.findByText("The audit log has been altered")).toBeInTheDocument();
    expect(screen.getByText(/Entry #17 does not match the chain/)).toBeInTheDocument();
  });

  it("lists the restores the log holds", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /audit": ok({ items: [auditEntry(1, "user.login")] }),
      "GET /audit/verify": ok({
        checked: 40,
        restores: [
          { id: 50, occurredAt: "2026-11-20T10:00:00Z", action: "audit_log.restored", resumesAfter: { id: 40, occurredAt: "2026-11-20T09:00:00Z" }, firstAfterId: null, discarded: "yes" },
          { id: 60, occurredAt: "2026-11-21T10:00:00Z", action: "audit_log.restored", resumesAfter: null, firstAfterId: null, discarded: "no" },
        ],
      }),
      "GET /organizations": ok({ items: [] }),
    });
    renderApp("/settings?tab=audit");
    await user.click(await screen.findByRole("button", { name: "Verify integrity" }));
    expect(await screen.findByText(/Restored from a backup on .*any records written between .* are not in this log/)).toBeInTheDocument();
    expect(screen.getByText(/Moved on .*nothing was discarded/)).toBeInTheDocument();
  });
  it("settles a restricted audit log from the banner, with the options of the command", async () => {
    const user = userEvent.setup();
    let restricted = true;
    const server = installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /audit/state": () => ok({ restricted, reason: "identity_missing" }),
      "GET /audit": ok({ items: [auditEntry(1, "user.login")] }),
      "GET /organizations": ok({ items: [] }),
      "POST /audit/restored": (r) => {
        const body = r.body as { discarded: string };
        if (body.discarded === "bad") return fail(422, "validation_failed", "Check the form.", { discarded: "the hash must be 64 hexadecimal digits or none" });
        restricted = false;
        return ok({ id: 70, forwardingStopped: true });
      },
    });
    renderApp("/settings?tab=audit");
    expect(await screen.findByText("The audit log is restricted")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Record the restore" }));
    const dialog = await screen.findByRole("dialog");
    await user.type(within(dialog).getByLabelText(/Last record of the server this replaces/), "bad");
    await user.click(within(dialog).getByRole("button", { name: "Record the restore" }));
    expect(await within(dialog).findByText("the hash must be 64 hexadecimal digits or none")).toBeInTheDocument();
    expect(screen.getByText("The audit log is restricted")).toBeInTheDocument();

    await user.clear(within(dialog).getByLabelText(/Last record of the server this replaces/));
    await user.type(within(dialog).getByLabelText(/Last record of the server this replaces/), "1796000000000000:none");
    await user.type(within(dialog).getByLabelText(/Resumes after record/), "12x3");
    await user.click(within(dialog).getByRole("checkbox", { name: /Turn audit forwarding off/ }));
    await user.click(within(dialog).getByRole("button", { name: "Record the restore" }));
    await waitFor(() => expect(screen.queryByText("The audit log is restricted")).not.toBeInTheDocument());
    expect(server.callsTo("POST /audit/restored").at(-1)?.body).toEqual({
      discarded: "1796000000000000:none", resumesAfter: 123, force: false, stopForwarding: true,
    });
  });

  it("shows no button to a user who is not a super administrator", async () => {
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false })),
      "GET /audit/state": ok({ restricted: true, reason: "identity_missing" }),
      "GET /audit": ok({ items: [] }),
      "GET /organizations": ok({ items: [] }),
    });
    renderApp("/settings?tab=audit");
    expect(await screen.findByText("The audit log is restricted")).toBeInTheDocument();
    expect(screen.getByText(/A super administrator can settle it here/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Record the restore" })).not.toBeInTheDocument();
  });
});

describe("account", () => {
  const routes = {
    ...baseRoutes(sessionView()),
    "GET /auth/sessions": ok({ items: [sessionItem("s-me", { current: true }), sessionItem("s-old", { userAgent: "Mozilla/5.0 (Windows NT 10.0) Gecko/20100101 Firefox/133.0" })] }),
    "GET /auth/security-keys": ok({ items: [] }),
  };

  it("changes the password", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes,
      "POST /auth/password": ok(sessionView({ csrfToken: "csrf-after-change" })),
      "DELETE /auth/sessions/:id": noContent,
      "GET /audit": ok({ items: [] }),
    });
    renderApp("/account");
    const card = (await screen.findByRole("heading", { name: "Password" })).closest("section") ?? document.body;
    const change = within(card as HTMLElement).getByRole("button", { name: "Change password" });
    await user.type(screen.getByLabelText(/^Current password/), "old password value");
    await user.type(screen.getByLabelText(/^New password/), "a brand new passphrase");
    await user.type(screen.getByLabelText(/^Confirm new password/), "a brand new passphrasx");
    expect(change).toBeDisabled();
    await user.clear(screen.getByLabelText(/^Confirm new password/));
    await user.type(screen.getByLabelText(/^Confirm new password/), "a brand new passphrase");
    await user.click(change);
    expect(await screen.findByText("Password changed. Your other sessions were signed out.")).toBeInTheDocument();
    expect(server.call("POST /auth/password").body).toEqual({ currentPassword: "old password value", newPassword: "a brand new passphrase" });
    expect(screen.getByLabelText(/^Current password/)).toHaveValue("");
    // The session goes on under the token the server returned, so later changes carry its new CSRF token.
    const row = (await screen.findByText("Firefox on Windows")).closest("tr") as HTMLElement;
    await user.click(within(row).getByRole("button", { name: "Sign out" }));
    await screen.findByText("That session was signed out.");
    expect(server.call("DELETE /auth/sessions/:id").headers["x-csrf-token"]).toBe("csrf-after-change");
  });

  it("lists sessions and signs another one out", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes, "DELETE /auth/sessions/:id": noContent, "GET /audit": ok({ items: [] }) });
    renderApp("/account");
    const row = (await screen.findByText("Firefox on Windows")).closest("tr") as HTMLElement;
    expect(screen.getByText("This browser")).toBeInTheDocument();
    await user.click(within(row).getByRole("button", { name: "Sign out" }));
    expect(await screen.findByText("That session was signed out.")).toBeInTheDocument();
    expect(server.call("DELETE /auth/sessions/:id").params.id).toBe("s-old");
  });
});
