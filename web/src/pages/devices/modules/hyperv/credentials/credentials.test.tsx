import { afterEach, describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { setStepUpHandler } from "../../../../../api/client";
import type { Permission } from "../../../../../api/types";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { HYPERV_SECTIONS } from "../sections";
import { Credentials } from "./Credentials";
import { RemoteAccessTab } from "../../../../organizations/tabs/RemoteAccessTab";
import { RemoteAccountCards } from "../../../../organizations/tabs/RemoteAccountCards";

// The Hyper-V tab's Credentials section and the accounts editor of an organization, a site and a group (HV-2): what a session
// would sign in with, where each account is kept, and one editor for every level. No password is ever shown.

const HOST = device("d1", "EASYRMM-HV", { deviceGroupId: "grp1", deviceGroupName: "Servers" });
const PERMS: Permission[] = ["org.view", "org.manage", "device.view", "device.remote_desktop", "hyperv.view", "device.rdp_credentials.save", "device.rdp_credentials.manage_shared"];

const row = (id: string, level: string, levelName: string, purpose: string, scope: string, extra: object = {}) => ({
  id, level, targetId: "t", targetName: levelName, levelName, purpose, scope, label: "Default admin", domain: "CORP", username: "hv-admin", ...extra,
});
const page = (accounts: object[], extra: object = {}) => ({ accounts, sharedEnabled: true, canSave: true, canManageShared: true, canUseShared: true, ...extra });

function install(extra: Record<string, unknown> = {}, perms: Permission[] = PERMS) {
  return installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: perms, globalPermissions: perms })),
    "GET /devices/d1/rdp-credentials": ok({ credentials: [], sharedEnabled: true, canManageShared: true, canUseShared: true }),
    "GET /devices/d1/saved-accounts/resolve": (r: FakeRequest) => ok({ candidates: r.query.get("purpose") === "host" ? [] : [] }),
    "GET /saved-accounts": (r: FakeRequest) => ok(page([], { level: r.query.get("level") })),
    "PUT /saved-accounts": ok({}),
    "DELETE /saved-accounts/:id": noContent,
    ...extra,
  });
}

afterEach(() => setStepUpHandler(null));

describe("the Credentials section of the Hyper-V tab", () => {
  it("is a section of the tab, for people who may open a remote desktop", () => {
    const s = HYPERV_SECTIONS.find((x) => x.id === "credentials");
    expect(s?.label).toBe("Credentials");
    expect(s?.permission).toBe("device.remote_desktop");
  });

  it("says what a console and a remote desktop would use when nothing is saved: a temporary account, and a prompt", async () => {
    install();
    renderWithProviders(<Credentials device={HOST} />);
    expect(await screen.findByText(/None\. The console makes a temporary account on the host for each session\./)).toBeInTheDocument();
    expect(screen.getByText(/None\. Remote desktop asks for a user name and password\./)).toBeInTheDocument();
  });

  it("names the account in use and the level it comes from", async () => {
    install({
      "GET /devices/d1/saved-accounts/resolve": (r: FakeRequest) =>
        ok({
          candidates: r.query.get("purpose") === "host"
            ? [{ id: "a1", level: "site", levelName: "Head office", scope: "shared", label: "Host admin", domain: "HV", username: "hvadmin" }]
            : [{ id: "a2", level: "device", levelName: "EASYRMM-HV", scope: "user", label: "Mine", domain: "", username: "me" }, { id: "a3", level: "organization", levelName: "Northwind Traders", scope: "shared", label: "x", domain: "", username: "y" }],
        }),
    });
    renderWithProviders(<Credentials device={HOST} />);
    expect(await screen.findByText(/HV\\hvadmin/)).toBeInTheDocument();
    expect(screen.getByText(/inherited from site Head office/)).toBeInTheDocument();
    expect(screen.getByText(/kept on this computer/)).toBeInTheDocument();
    // Only the first of the chain is the one in use.
    expect(screen.queryByText(/inherited from organization Northwind Traders/)).toBeNull();
  });

  it("has one editor for the host, its group, its site and its organization, each asked its own level", async () => {
    const api = install();
    renderWithProviders(<Credentials device={HOST} />);
    for (const title of ["This computer: EASYRMM-HV", "Group: Servers", "Site: Head office", "Organization: Northwind Traders"]) {
      expect(await screen.findByRole("heading", { name: title })).toBeInTheDocument();
    }
    await waitFor(() => expect(api.callsTo("GET /saved-accounts")).toHaveLength(3));
    expect(api.callsTo("GET /saved-accounts").map((c) => `${c.query.get("level")}:${c.query.get("targetId")}`).sort()).toEqual(["group:grp1", "organization:o1", "site:s1"]);
  });

  it("has no group editor for a host that is in no group", async () => {
    install();
    renderWithProviders(<Credentials device={{ ...HOST, deviceGroupId: null }} />);
    await screen.findByRole("heading", { name: "Site: Head office" });
    expect(screen.queryByRole("heading", { name: /^Group:/ })).toBeNull();
  });

  it("saves a site's account: the password goes once, leaves the form, and is never shown", async () => {
    const user = userEvent.setup();
    const api = install();
    renderWithProviders(<Credentials device={HOST} />);
    const section = await screen.findByRole("region", { name: "Guest account at Site: Head office" });
    await user.click(within(section).getByRole("button", { name: "Add my own" }));
    const dialog = await screen.findByRole("dialog", { name: "Add a remote desktop account" });
    await user.type(within(dialog).getByLabelText(/^User name/), "guestadmin");
    await user.type(within(dialog).getByLabelText(/^Password/), "s3cret-pw");
    await user.type(within(dialog).getByLabelText(/^Domain/), "CORP");
    await user.click(within(dialog).getByRole("radio", { name: "Everyone here" }));
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(api.callsTo("PUT /saved-accounts")).toHaveLength(1));
    expect(api.call("PUT /saved-accounts").body).toEqual({ level: "site", targetId: "s1", purpose: "guest", scope: "shared", label: "", domain: "CORP", username: "guestadmin", password: "s3cret-pw" });
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "Add a remote desktop account" })).toBeNull());
    expect(document.body).not.toHaveTextContent("s3cret-pw");
    expect(Array.from(document.querySelectorAll("input")).every((i) => i.value !== "s3cret-pw")).toBe(true);
  });

  it("shows an account, flags a shared one nobody used for 180 days, edits and deletes it", async () => {
    const user = userEvent.setup();
    const api = install({
      "GET /saved-accounts": (r: FakeRequest) => ok(r.query.get("level") === "organization" ? page([row("a1", "organization", "Northwind Traders", "host", "shared", { unused: true })]) : page([])),
    });
    renderWithProviders(<Credentials device={HOST} />);
    const section = await screen.findByRole("region", { name: "Host account at Organization: Northwind Traders" });
    expect(within(section).getByText("CORP\\hv-admin")).toBeInTheDocument();
    expect(within(section).getByText("Shared")).toBeInTheDocument();
    expect(within(section).getByText("not used for 180 days")).toBeInTheDocument();
    // A level keeps several (ADR-0126): another can be added beside it.
    expect(within(section).getByRole("button", { name: "Add a shared account" })).toBeInTheDocument();
    expect(within(section).getByText("Not used yet")).toBeInTheDocument();
    await user.click(within(section).getByRole("button", { name: "Edit Default admin" }));
    const dialog = await screen.findByRole("dialog", { name: "Edit a host account" });
    expect(within(dialog).getByLabelText(/^User name/)).toHaveValue("hv-admin");
    expect(within(dialog).getByLabelText(/^New password/)).toHaveValue("");
    await user.click(within(dialog).getByRole("button", { name: "Cancel" }));
    await user.click(within(section).getByRole("button", { name: "Delete Default admin" }));
    await waitFor(() => expect(api.callsTo("DELETE /saved-accounts/:id")).toHaveLength(1));
    expect(api.call("DELETE /saved-accounts/:id").path).toBe("/saved-accounts/a1");
  });

  it("lists several accounts with their default, moves the default, and edits one without sending a password", async () => {
    const user = userEvent.setup();
    const api = install({
      "GET /saved-accounts": (r: FakeRequest) =>
        ok(
          r.query.get("level") === "site"
            ? page([
                row("a1", "site", "Head office", "guest", "shared", { isDefault: true, lastUsedAt: "2026-12-01T10:00:00Z" }),
                row("a2", "site", "Head office", "guest", "shared", { label: "Second admin", isDefault: false }),
              ])
            : page([]),
        ),
      "PUT /saved-accounts/:id": ok({}),
      "PUT /saved-accounts/:id/default": ok({}),
    });
    renderWithProviders(<Credentials device={{ ...HOST, deviceGroupId: null }} />);
    const section = await screen.findByRole("region", { name: "Guest account at Site: Head office" });
    expect(within(section).getByText("Default")).toBeInTheDocument();
    expect(within(section).getByText(/^Last used /)).toBeInTheDocument();
    expect(within(section).queryByRole("button", { name: "Set Default admin as default" })).toBeNull();
    await user.click(within(section).getByRole("button", { name: "Set Second admin as default" }));
    await waitFor(() => expect(api.callsTo("PUT /saved-accounts/:id/default")).toHaveLength(1));
    expect(api.call("PUT /saved-accounts/:id/default").path).toBe("/saved-accounts/a2/default");
    await user.click(within(section).getByRole("button", { name: "Edit Second admin" }));
    const dialog = await screen.findByRole("dialog", { name: "Edit a remote desktop account" });
    expect(within(dialog).getByText("Leave empty to keep the saved password.")).toBeInTheDocument();
    await user.clear(within(dialog).getByLabelText(/^Label/));
    await user.type(within(dialog).getByLabelText(/^Label/), "Renamed");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(api.callsTo("PUT /saved-accounts/:id")).toHaveLength(1));
    expect(api.call("PUT /saved-accounts/:id").body).toEqual({ label: "Renamed", domain: "CORP", username: "hv-admin", password: "" });
    expect(api.callsTo("PUT /saved-accounts")).toHaveLength(0);
  });

  it("offers a technician their own account but no shared one, and says the shared level is off", async () => {
    install({ "GET /saved-accounts": ok(page([], { sharedEnabled: false, canManageShared: false })) }, ["device.view", "device.remote_desktop", "hyperv.view", "device.rdp_credentials.save"]);
    renderWithProviders(<Credentials device={{ ...HOST, deviceGroupId: null }} />);
    const section = await screen.findByRole("region", { name: "Host account at Site: Head office" });
    expect(within(section).getByRole("button", { name: "Add my own" })).toBeInTheDocument();
    expect(within(section).queryByRole("button", { name: "Add a shared account" })).toBeNull();
    expect((await screen.findAllByText(/Shared accounts are off for this organization/)).length).toBeGreaterThan(0);
  });

  it("keeps the dialog open with the server's reason when a save is refused", async () => {
    const user = userEvent.setup();
    install({ "PUT /saved-accounts": fail(422, "validation_failed", "x", { username: "Enter a user name of at most 255 characters." }) });
    renderWithProviders(<Credentials device={{ ...HOST, deviceGroupId: null }} />);
    const section = await screen.findByRole("region", { name: "Guest account at Site: Head office" });
    await user.click(within(section).getByRole("button", { name: "Add my own" }));
    const dialog = await screen.findByRole("dialog", { name: "Add a remote desktop account" });
    await user.type(within(dialog).getByLabelText(/^User name/), "x");
    await user.type(within(dialog).getByLabelText(/^Password/), "y");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    expect(await within(dialog).findByText("Enter a user name of at most 255 characters.")).toBeInTheDocument();
  });

  it("keeps the host's own accounts at its device level: a console account is marked for consoles when saved", async () => {
    const user = userEvent.setup();
    const api = install({
      "PUT /devices/d1/rdp-credentials": ok({ id: "0d3b8a52-6f0e-4a7e-9c0a-0b5f3a1d2e44", deviceId: "d1", scope: "user", label: "x", domain: "", username: "x", createdAt: "x", lastUsedAt: null }),
      "PUT /devices/d1/rdp-credentials/:id/vm-console": ok({}),
    });
    renderWithProviders(<Credentials device={{ ...HOST, deviceGroupId: null }} />);
    const section = await screen.findByRole("region", { name: "Host account at This computer: EASYRMM-HV" });
    // The computer itself has no guest account: that is a virtual machine's, kept on the levels above or on the guest's own page.
    expect(screen.queryByRole("region", { name: "Guest account at This computer: EASYRMM-HV" })).toBeNull();
    await user.click(within(section).getByRole("button", { name: "Add my own" }));
    const dialog = await screen.findByRole("dialog", { name: "Add a host account" });
    await user.type(within(dialog).getByLabelText(/^User name/), "hvadmin");
    await user.type(within(dialog).getByLabelText(/^Password/), "pw");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(api.callsTo("PUT /devices/d1/rdp-credentials/:id/vm-console")).toHaveLength(1));
    expect(api.call("PUT /devices/d1/rdp-credentials").body).toMatchObject({ username: "hvadmin", password: "pw" });
    expect(api.call("PUT /devices/d1/rdp-credentials/:id/vm-console").body).toEqual({ allowed: true });
  });
});

describe("the same editor on the organization, site and group pages", () => {
  for (const level of ["organization", "site"] as const) {
    it(`puts the ${level}'s accounts in two cards on its Credentials tab`, async () => {
      const api = install();
      renderWithProviders(<RemoteAccountCards level={level} id="x1" organizationId="o1" name="Northwind Traders" />);
      expect(await screen.findByRole("heading", { name: "Remote desktop accounts" })).toBeInTheDocument();
      expect(screen.getByRole("heading", { name: "Hyper-V host accounts" })).toBeInTheDocument();
      await waitFor(() => expect(api.callsTo("GET /saved-accounts").length).toBeGreaterThan(0));
      expect(api.call("GET /saved-accounts").query.get("level")).toBe(level);
      expect(api.call("GET /saved-accounts").query.get("targetId")).toBe("x1");
    });
  }

  it("shows no account cards to a person who may not open a remote desktop", async () => {
    const api = install({}, ["device.view", "org.view"]);
    renderWithProviders(<RemoteAccountCards level="site" id="s1" organizationId="o1" name="Head office" />);
    await waitFor(() => expect(api.callsTo("GET /auth/session").length).toBeGreaterThan(0));
    expect(screen.queryByRole("heading", { name: "Remote desktop accounts" })).toBeNull();
    expect(api.callsTo("GET /saved-accounts")).toHaveLength(0);
  });

  it("keeps the group's accounts on its Remote access tab", async () => {
    const api = install({ "GET /device-groups/:id": ok({ id: "g1", name: "Servers" }) });
    renderWithProviders(<RemoteAccessTab level="group" id="g1" />);
    expect(await screen.findByRole("heading", { name: "Remote desktop accounts" })).toBeInTheDocument();
    expect(screen.getByRole("heading", { name: "Hyper-V host accounts" })).toBeInTheDocument();
    await waitFor(() => expect(api.callsTo("GET /saved-accounts").length).toBeGreaterThan(0));
    expect(api.call("GET /saved-accounts").query.get("level")).toBe("group");
  });

  for (const level of ["organization", "site"] as const) {
    it(`leaves the ${level}'s Remote access tab its settings and a line pointing to Credentials`, async () => {
      const api = install({
        "GET /organizations/:id/rdp-credentials-settings": ok({ sharedEnabled: true }),
        "GET /wallpaper/organizations/:id": ok({ design: "Default", show: true }),
        "GET /sites/:id": ok({ id: "x1", organizationId: "o1", name: "Head office" }),
      });
      renderWithProviders(<RemoteAccessTab level={level} id="x1" />);
      expect(await screen.findByRole("link", { name: "Credentials tab" })).toHaveAttribute("href", expect.stringContaining("tab=credentials"));
      const box = /Allow one shared credential per computer/;
      if (level === "organization") expect(await screen.findByRole("checkbox", { name: box })).toBeInTheDocument();
      else expect(screen.queryByRole("checkbox", { name: box })).toBeNull();
      expect(api.callsTo("GET /saved-accounts")).toHaveLength(0);
    });
  }
});
