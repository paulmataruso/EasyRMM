import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { AutoInstallItem, OfficeDeployment, OfficeDeploymentDevice, OfficeOptions } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const ORG = "22222222-2222-4222-8222-222222222222";
const SITE = "44444444-4444-4444-8444-444444444444";
const MANAGER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "software.view", "software.manage"] });

const OPTIONS: OfficeOptions = {
  families: [{ id: "ltsc2024", name: "Office LTSC 2024", description: "Volume licence.", licensing: "volume", defaultChannel: "PerpetualVL2024", supportsShared: false, eea: false }],
  products: [{ id: "ProPlus2024Volume", name: "Office LTSC Professional Plus 2024", family: "ltsc2024", role: "suite", licensing: "volume", edition: "pro" }],
  channels: [{ id: "PerpetualVL2024", name: "Long-term (2024)", description: "Security updates only.", families: ["ltsc2024"], builds: [] }],
  languages: [{ id: "en-us", name: "English (United States)" }],
  excludeApps: [],
  removeOld: [{ id: "none", name: "Keep other Office versions", description: "Install beside what is there." }],
  maxLanguages: 10,
  defaultKmsPort: 1688,
  feedAsOf: "2026-12-10T00:00:00Z",
  feedStale: false,
};

const DEPLOYMENT: OfficeDeployment = {
  id: "55555555-5555-4555-8555-555555555555",
  organizationId: ORG,
  name: "Front office",
  scope: "org",
  siteId: null,
  siteName: "",
  groupId: null,
  groupName: "",
  config: { products: ["ProPlus2024Volume"], channel: "PerpetualVL2024", edition: "64", languages: ["en-us"], activation: { mode: "kms" }, acceptEula: true, source: "easyrmm" },
  source: "easyrmm",
  autoInstall: false,
  enabled: true,
  lastInstalledAt: null,
  lastInstalledDevices: null,
  payload: { state: "downloading", build: "16.0.17932.20500", totalBytes: 4_000_000_000, doneBytes: 1_000_000_000 },
};

const DEVICES: OfficeDeploymentDevice[] = [
  { deviceId: "a", name: "DESK-1", siteId: SITE, status: "pending", attempts: 0, nextAttemptAt: null, lastAttemptAt: null, running: false },
  { deviceId: "b", name: "DESK-2", siteId: SITE, status: "compliant", attempts: 0, nextAttemptAt: null, lastAttemptAt: null, running: false },
];

function routes(extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(MANAGER),
    "GET /software/office/options": ok(OPTIONS),
    "GET /software/catalog": ok({ items: [] }),
    "GET /software/policies": ok({ items: [] }),
    "GET /software/office/deployments": ok({ items: [DEPLOYMENT] }),
    "GET /software/autoinstall": ok({ items: [] }),
    "GET /organizations": ok({ items: [org(ORG, "Acme")] }),
    "GET /organizations/:id": ok(org(ORG, "Acme")),
    "GET /organizations/:id/sites": ok({ items: [] }),
    "GET /sites": ok({ items: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("Office deployments", () => {
  it("lists a deployment with where it applies, the state of the server's files and the switch for new computers", async () => {
    installFakeApi(routes());
    renderApp("/software?tab=office");
    expect(await screen.findByText("Front office")).toBeInTheDocument();
    expect(screen.getByText("Whole organization")).toBeInTheDocument();
    expect(screen.getByText(/Downloading 25% of/)).toBeInTheDocument();
    expect(screen.getByRole("checkbox", { name: "Install Front office on new computers" })).not.toBeChecked();
    expect(screen.getByText("Not installed yet")).toBeInTheDocument();
  });

  it("turns installing on new computers on with the deployment's own settings kept", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ "PUT /software/office/deployments/:id": ok({ ...DEPLOYMENT, autoInstall: true }) }));
    renderApp("/software?tab=office");
    await user.click(await screen.findByRole("checkbox", { name: "Install Front office on new computers" }));
    await waitFor(() => expect(server.callsTo("PUT /software/office/deployments/:id")).toHaveLength(1));
    expect(server.call("PUT /software/office/deployments/:id").body).toMatchObject({
      name: "Front office",
      scope: "org",
      autoInstall: true,
      config: { products: ["ProPlus2024Volume"], source: "easyrmm", acceptEula: true },
    });
  });

  it("offers a retry for files that failed to download, and installs nothing until they are there", async () => {
    const user = userEvent.setup();
    const failed = { ...DEPLOYMENT, payload: { state: "failed" as const, build: "", totalBytes: 0, doneBytes: 0, error: "The server's disk has 1.0 GB free." } };
    const server = installFakeApi(routes({ "GET /software/office/deployments": ok({ items: [failed] }), "POST /software/office/deployments/:id/prepare": ok(DEPLOYMENT) }));
    renderApp("/software?tab=office");
    expect(await screen.findByText("Download failed")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Install Front office now" })).toBeDisabled();
    await user.click(screen.getByRole("button", { name: "Try again" }));
    await waitFor(() => expect(server.callsTo("POST /software/office/deployments/:id/prepare")).toHaveLength(1));
  });

  it("installs now on the computers that need it, or on the ones chosen", async () => {
    const user = userEvent.setup();
    const ready = { ...DEPLOYMENT, payload: { state: "ready" as const, build: "16.0.17932.20500", totalBytes: 1, doneBytes: 1 } };
    const server = installFakeApi(
      routes({
        "GET /software/office/deployments": ok({ items: [ready] }),
        "GET /software/office/deployments/:id/devices": ok({ items: DEVICES }),
        "POST /software/office/deployments/:id/install": ok({ devices: 1, compliant: 1, blocked: 0, jobId: "99999999-9999-4999-8999-999999999999" }),
      }),
    );
    renderApp("/software?tab=office");
    await user.click(await screen.findByRole("button", { name: "Install Front office now" }));
    const dialog = await screen.findByRole("dialog", { name: "Install Front office" });
    expect(await within(dialog).findByText("Needs Office")).toBeInTheDocument();
    expect(within(dialog).getByText("Has Office")).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Install on 1 computer that need it" }));
    await waitFor(() => expect(server.callsTo("POST /software/office/deployments/:id/install")).toHaveLength(1));
    expect(server.call("POST /software/office/deployments/:id/install").body).toEqual({ deviceIds: [] });
    expect(await within(dialog).findByRole("link", { name: /Started on 1 computer/ })).toHaveAttribute("href", "/jobs/99999999-9999-4999-8999-999999999999");
    // Choosing a computer narrows the install to it.
    await user.click(within(dialog).getByRole("checkbox", { name: "Choose DESK-2" }));
    await user.click(within(dialog).getByRole("button", { name: "Install on 1 chosen computer" }));
    await waitFor(() => expect(server.callsTo("POST /software/office/deployments/:id/install")).toHaveLength(2));
    expect(server.call("POST /software/office/deployments/:id/install", 1).body).toEqual({ deviceIds: ["b"] });
  });

  it("makes a deployment in the wizard: scope, source, installing on new computers, and the licence terms", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes({
        "GET /software/office/deployments": ok({ items: [] }),
        "GET /sites": ok({ items: [{ id: SITE, organizationId: ORG, name: "HQ" }] }),
        "POST /software/office/deployments": { status: 201, body: DEPLOYMENT },
      }),
    );
    renderApp(`/software?tab=office&organizationId=${ORG}`);
    await user.click(await screen.findByRole("button", { name: "New deployment" }));
    const dialog = await screen.findByRole("dialog", { name: "New Office deployment" });
    await user.click(await within(dialog).findByRole("radio", { name: /Office LTSC 2024/ }));
    for (let i = 0; i < 3; i++) await user.click(within(dialog).getByRole("button", { name: "Next" }));
    // The last step names it and says where it applies; nothing is sent until the terms are accepted.
    await user.type(within(dialog).getByLabelText("Name"), "Front office");
    await user.selectOptions(within(dialog).getByLabelText("Applies to"), "site");
    await user.click(within(dialog).getByRole("button", { name: "Save deployment" }));
    expect(await within(dialog).findByText("Choose the site.")).toBeInTheDocument();
    expect(server.callsTo("POST /software/office/deployments")).toHaveLength(0);
    await user.selectOptions(within(dialog).getByLabelText("Site"), SITE);
    await user.click(within(dialog).getByRole("radio", { name: /From EasyRMM/ }));
    await user.click(within(dialog).getByRole("checkbox", { name: /Install automatically on new computers/ }));
    await user.click(within(dialog).getByRole("checkbox", { name: /I accept/ }));
    await user.click(within(dialog).getByRole("button", { name: "Save deployment" }));
    await waitFor(() => expect(server.callsTo("POST /software/office/deployments")).toHaveLength(1));
    const body = server.call("POST /software/office/deployments").body as Record<string, unknown>;
    expect(body).toMatchObject({
      organizationId: ORG,
      name: "Front office",
      scope: "site",
      siteId: SITE,
      groupId: null,
      autoInstall: true,
      config: { products: ["ProPlus2024Volume"], channel: "PerpetualVL2024", removeOld: "none", acceptEula: true, source: "easyrmm" },
    });
    // What a saved deployment never keeps.
    expect(body.config).not.toHaveProperty("closeApps");
  });
});

describe("Installs on check-in", () => {
  const ITEMS: AutoInstallItem[] = [
    { kind: "policy", id: "p1", name: "7-Zip", source: "choco", scope: "org", siteName: "", groupName: "", inherited: true, installs: true },
    { kind: "office", id: "d1", name: "Front office", source: "office", scope: "group", siteName: "HQ", groupName: "Front desk", inherited: false, installs: false, overrides: "org" },
  ];

  it("shows what a scope installs and inherits, and the opt-outs", async () => {
    const server = installFakeApi(routes({ "GET /software/autoinstall": ok({ items: ITEMS }) }));
    renderApp(`/organizations/${ORG}?tab=software`);
    expect(await screen.findByText("7-Zip")).toBeInTheDocument();
    expect(screen.getByText("Inherited")).toBeInTheDocument();
    expect(screen.getByText("Installs")).toBeInTheDocument();
    expect(screen.getByText("Opted out")).toBeInTheDocument();
    expect(screen.getByText("Group Front desk (HQ)")).toBeInTheDocument();
    expect(server.call("GET /software/autoinstall").query.get("organizationId")).toBe(ORG);
  });

  it("explains itself when nothing installs", async () => {
    installFakeApi(routes());
    renderApp(`/organizations/${ORG}?tab=software`);
    expect(await screen.findByText("Nothing installs on check-in here")).toBeInTheDocument();
  });

  it("is a switch of a policy: only for an install, sent with the policy", async () => {
    const user = userEvent.setup();
    const entry = { id: "66666666-6666-4666-8666-666666666666", organizationId: ORG, name: "7-Zip", identifier: "7zip", source: "choco", versionConstraint: "", installCommand: "", uninstallCommand: "", notes: "", enabled: true, createdAt: "", updatedAt: "" };
    const server = installFakeApi(routes({ "GET /software/catalog": ok({ items: [entry] }), "POST /software/policies": { status: 201, body: {} } }));
    renderApp(`/organizations/${ORG}?tab=software`);
    await user.click(await screen.findByRole("button", { name: "New policy" }));
    const dialog = await screen.findByRole("dialog", { name: "New policy" });
    // A remove or update policy does not install on check-in.
    await user.selectOptions(within(dialog).getByLabelText(/^Action/), "remove");
    expect(within(dialog).queryByRole("checkbox", { name: /Install on check-in/ })).not.toBeInTheDocument();
    await user.selectOptions(within(dialog).getByLabelText(/^Action/), "install");
    const box = within(dialog).getByRole("checkbox", { name: /Install on check-in/ });
    expect(box).not.toBeChecked();
    await user.click(box);
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("POST /software/policies")).toHaveLength(1));
    expect(server.call("POST /software/policies").body).toMatchObject({ catalogEntryId: entry.id, action: "install", scope: "org", autoInstall: true });
  });
});
