import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { CatalogEntry, OfficeOptions } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { renderApp } from "../../test/render";
import { buildSavedRequest, choicesFromRequest, defaultChoices, officeSteps, packageNameProblem } from "./softwareOfficeText";

const ORG = "22222222-2222-4222-8222-222222222222";
const MANAGER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "software.view", "software.manage"] });

const OPTIONS: OfficeOptions = {
  families: [
    { id: "m365", name: "Microsoft 365 Apps", description: "Subscription, signs in.", licensing: "signin", defaultChannel: "Current", supportsShared: true, eea: true },
    { id: "ltsc2024", name: "Office LTSC 2024", description: "Volume licence.", licensing: "volume", defaultChannel: "PerpetualVL2024", supportsShared: false, eea: false },
  ],
  products: [
    { id: "O365ProPlusRetail", name: "Microsoft 365 Apps for enterprise", family: "m365", role: "suite", licensing: "signin", edition: "enterprise" },
    { id: "ProPlus2024Volume", name: "Office LTSC Professional Plus 2024", family: "ltsc2024", role: "suite", licensing: "volume", edition: "pro" },
    { id: "VisioPro2024Volume", name: "Visio LTSC Professional 2024", family: "ltsc2024", role: "visio", licensing: "volume" },
  ],
  channels: [
    { id: "Current", name: "Current", description: "Monthly features.", families: ["m365"], builds: [] },
    { id: "PerpetualVL2024", name: "Long-term (2024)", description: "Security updates only.", families: ["ltsc2024"], builds: [] },
  ],
  languages: [{ id: "en-us", name: "English (United States)" }],
  excludeApps: [],
  removeOld: [
    { id: "none", name: "Keep other Office versions", description: "Install beside what is there." },
    { id: "both", name: "Remove both", description: "Both." },
  ],
  maxLanguages: 10,
  defaultKmsPort: 1688,
  feedAsOf: "2026-12-07T00:00:00Z",
  feedStale: false,
};

const SAVED: CatalogEntry = {
  id: "11111111-1111-4111-8111-111111111111",
  organizationId: ORG,
  name: "Office LTSC 2024 Pro Plus (64-bit)",
  identifier: "Office LTSC 2024 Pro Plus (64-bit)",
  source: "office",
  versionConstraint: "",
  installCommand: "",
  uninstallCommand: "",
  notes: "",
  enabled: true,
  officeConfig: {
    products: ["ProPlus2024Volume", "VisioPro2024Volume"],
    channel: "PerpetualVL2024",
    edition: "32",
    languages: ["en-us"],
    removeOld: "none",
    activation: { mode: "kms", kmsHost: "kms.acme.test", kmsPort: 1689 },
    acceptEula: true,
  },
  createdAt: "2026-12-07T10:00:00Z",
  updatedAt: "2026-12-07T10:00:00Z",
};

function routes(extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(MANAGER),
    "GET /software/office/options": ok(OPTIONS),
    "GET /software/catalog": ok({ items: [SAVED] }),
    "GET /software/policies": ok({ items: [] }),
    "GET /software/office/deployments": ok({ items: [] }),
    "GET /organizations": ok({ items: [{ id: ORG, name: "Acme", siteCount: 1, deviceCount: 3 }] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("saved Office choices", () => {
  it("never keep closing apps or removing older Office", () => {
    const c = { ...defaultChoices(OPTIONS, "ltsc2024"), closeApps: true, removeOld: "both" as const };
    const r = buildSavedRequest(c, OPTIONS);
    expect(r.closeApps).toBeUndefined();
    expect(r.removeOld).toBe("none");
    expect(r.acceptEula).toBe(true);
  });

  it("come back into the wizard's choices for editing", () => {
    const c = choicesFromRequest(SAVED.officeConfig!, OPTIONS);
    expect(c).toMatchObject({ family: "ltsc2024", suite: "ProPlus2024Volume", visio: "VisioPro2024Volume", edition: "32", kmsCustom: true, kmsHost: "kms.acme.test", kmsPort: "1689", removeOld: "none", closeApps: false });
  });

  it("have a catalog wizard that stops at saving", () => {
    expect(officeSteps(true).map((s) => s.id)).toEqual(["edition", "setup", "activation", "save"]);
    expect(officeSteps(false).map((s) => s.id)).toEqual(["edition", "setup", "activation", "remove", "save", "review"]);
  });

  it("need a name the server accepts", () => {
    expect(packageNameProblem("")).not.toBe("");
    expect(packageNameProblem("Office LTSC 2024 Pro Plus (64-bit)")).toBe("");
    expect(packageNameProblem("<script>")).not.toBe("");
  });
});

describe("the catalog's Office source", () => {
  it("shows a saved package read-only and edits it in the wizard", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ "PUT /software/catalog/:id": ok(SAVED) }));
    renderApp("/software");
    expect(await screen.findByText(/KMS kms\.acme\.test/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: `Edit ${SAVED.name}` }));
    const dialog = await screen.findByRole("dialog", { name: `Edit ${SAVED.name}` });
    // Prefilled from the saved choice; 32-bit was saved.
    await user.click(await within(dialog).findByRole("button", { name: /Languages/ }));
    expect(within(dialog).getByRole("radio", { name: /32-bit/ })).toBeChecked();
    for (let i = 0; i < 2; i++) await user.click(within(dialog).getByRole("button", { name: "Next" }));
    // The save step has the name, the licence and the note about what is never saved.
    expect(within(dialog).getByLabelText("Package name")).toHaveValue(SAVED.name);
    expect(within(dialog).getByText(/never closes open Office apps/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Save package" }));
    expect(await within(dialog).findByText("Accept Microsoft's licence terms for the computers this package is applied to.")).toBeInTheDocument();
    await user.click(within(dialog).getByRole("checkbox", { name: /I accept/ }));
    await user.click(within(dialog).getByRole("button", { name: "Save package" }));
    await waitFor(() => expect(server.callsTo("PUT /software/catalog/:id")).toHaveLength(1));
    expect(server.call("PUT /software/catalog/:id").body).toMatchObject({
      source: "office",
      identifier: SAVED.name,
      office: { products: ["ProPlus2024Volume", "VisioPro2024Volume"], edition: "32", removeOld: "none", acceptEula: true, activation: { mode: "kms", kmsHost: "kms.acme.test", kmsPort: 1689 } },
    });
    expect(server.call("PUT /software/catalog/:id").body).not.toHaveProperty("office.closeApps");
  });

  it("starts the wizard from the Source choice in Add package and creates the entry", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ "GET /software/catalog": ok({ items: [] }), "POST /software/catalog": { status: 201, body: SAVED } }));
    renderApp("/software");
    await user.click(await screen.findByRole("button", { name: "Add package" }));
    const form = await screen.findByRole("dialog", { name: "Add package" });
    await user.selectOptions(within(form).getByLabelText(/Source/), "office");
    const dialog = await screen.findByRole("dialog", { name: "Add Microsoft Office package" });
    await user.click(await within(dialog).findByRole("radio", { name: /Office LTSC 2024/ }));
    for (let i = 0; i < 3; i++) await user.click(within(dialog).getByRole("button", { name: "Next" }));
    await user.selectOptions(within(dialog).getByLabelText("Organization"), ORG);
    await user.type(within(dialog).getByLabelText("Package name"), "Office LTSC 2024 Pro Plus (64-bit)");
    await user.click(within(dialog).getByRole("checkbox", { name: /I accept/ }));
    await user.click(within(dialog).getByRole("button", { name: "Save package" }));
    await waitFor(() => expect(server.callsTo("POST /software/catalog")).toHaveLength(1));
    expect(server.call("POST /software/catalog").body).toMatchObject({
      organizationId: ORG,
      source: "office",
      name: "Office LTSC 2024 Pro Plus (64-bit)",
      identifier: "Office LTSC 2024 Pro Plus (64-bit)",
      office: { products: ["ProPlus2024Volume"], channel: "PerpetualVL2024", removeOld: "none", acceptEula: true },
    });
  });
});

describe("the Microsoft Office tab", () => {
  const OTHER: CatalogEntry = { ...SAVED, id: "33333333-3333-4333-8333-333333333333", name: "jq", identifier: "jq", source: "apt", officeConfig: undefined };

  it("is the third tab and lists only Office packages, with the catalog's row actions", async () => {
    const user = userEvent.setup();
    installFakeApi(routes({ "GET /software/catalog": ok({ items: [SAVED, OTHER] }) }));
    renderApp("/software?tab=office");
    await screen.findByText(/KMS kms/);
    expect(screen.getAllByRole("tab").map((t) => t.textContent)).toEqual(["Catalog", "Microsoft Office", "Policies"]);
    expect(await screen.findByText(/KMS kms\.acme\.test/)).toBeInTheDocument();
    expect(screen.queryByText("jq")).not.toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Install Office" })).toBeInTheDocument();
    expect(screen.getByRole("checkbox", { name: `Enabled: ${SAVED.name}` })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: `Delete ${SAVED.name}` })).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: `Edit ${SAVED.name}` }));
    expect(await screen.findByRole("dialog", { name: `Edit ${SAVED.name}` })).toBeInTheDocument();
  });

  it("opens the Office wizard from Add Office package", async () => {
    const user = userEvent.setup();
    installFakeApi(routes());
    renderApp("/software?tab=office");
    await user.click(await screen.findByRole("button", { name: "Add Office package" }));
    expect(await screen.findByRole("dialog", { name: "Add Microsoft Office package" })).toBeInTheDocument();
  });

  it("explains itself when empty", async () => {
    installFakeApi(routes({ "GET /software/catalog": ok({ items: [] }) }));
    renderApp("/software?tab=office");
    expect(await screen.findByText(/An Office package holds your choices/)).toBeInTheDocument();
  });

  it("is where an old ?source=office link lands, and the catalog has no Source filter", async () => {
    installFakeApi(routes());
    const a = renderApp("/software?source=office");
    expect(await screen.findByRole("button", { name: "Add Office package" })).toBeInTheDocument();
    expect(screen.getByRole("tab", { name: "Microsoft Office" })).toHaveAttribute("aria-selected", "true");
    a.unmount();
    renderApp("/software");
    expect(await screen.findByText(/KMS kms\.acme\.test/)).toBeInTheDocument();
    expect(screen.queryByLabelText("Source")).not.toBeInTheDocument();
    expect(screen.getByText("Office")).toBeInTheDocument();
  });
});
