import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Device, Job, OfficeOptions } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, job, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { buildRequest, defaultChoices, kmsHostProblem, kmsPortProblem } from "./softwareOfficeText";

const location = () => screen.getByTestId("location").textContent;

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const WIN11 = device("d1", "FRONT-DESK", { agent: AGENT, canManageSoftware: true });
const SRV19 = device("d2", "HQ-SRV19", { agent: AGENT, canManageSoftware: true, osDescription: "Windows Server 2019" });
const LINUX: Partial<Device> = { platform: "linux", osDescription: "Debian GNU/Linux 13", agent: AGENT, canManageSoftware: true };

const TECHNICIAN = sessionView({
  isSuperAdmin: false,
  permissions: ["org.view", "site.view", "device.view", "software.view", "software.manage", "job.view", "job.manage"],
});

const OPTIONS: OfficeOptions = {
  families: [
    { id: "m365", name: "Microsoft 365 Apps", description: "Subscription, signs in.", licensing: "signin", defaultChannel: "Current", supportsShared: true, eea: true },
    { id: "ltsc2024", name: "Office LTSC 2024", description: "Volume licence.", licensing: "volume", defaultChannel: "PerpetualVL2024", supportsShared: false, eea: false },
  ],
  products: [
    { id: "O365ProPlusRetail", name: "Microsoft 365 Apps for enterprise", family: "m365", role: "suite", licensing: "signin", edition: "enterprise" },
    { id: "O365BusinessRetail", name: "Microsoft 365 Apps for business", family: "m365", role: "suite", licensing: "signin", edition: "business" },
    { id: "VisioProRetail", name: "Visio (subscription)", family: "m365", role: "visio", licensing: "signin" },
    { id: "ProPlus2024Volume", name: "Office LTSC Professional Plus 2024", family: "ltsc2024", role: "suite", licensing: "volume", edition: "pro" },
    { id: "Standard2024Volume", name: "Office LTSC Standard 2024", family: "ltsc2024", role: "suite", licensing: "volume", edition: "std" },
    { id: "VisioPro2024Volume", name: "Visio LTSC Professional 2024", family: "ltsc2024", role: "visio", licensing: "volume" },
  ],
  channels: [
    { id: "Current", name: "Current", description: "Monthly features.", families: ["m365"], latestVersion: "16.0.20527.20150", builds: [{ version: "16.0.20527.20150", availableOn: "2026-11-19" }] },
    { id: "MonthlyEnterprise", name: "Monthly Enterprise", description: "Predictable monthly.", families: ["m365"], builds: [] },
    { id: "PerpetualVL2024", name: "Long-term (2024)", description: "Security updates only.", families: ["ltsc2024"], builds: [] },
  ],
  languages: [
    { id: "en-us", name: "English (United States)" },
    { id: "fr-fr", name: "French (France)" },
    { id: "ar-sa", name: "Arabic", noAddon: true },
  ],
  excludeApps: [
    { family: "m365", apps: [{ id: "Teams", name: "Teams" }, { id: "Groove", name: "OneDrive (Groove)" }] },
    { family: "ltsc2024", apps: [{ id: "Lync", name: "Skype for Business" }] },
  ],
  removeOld: [
    { id: "none", name: "Keep other Office versions", description: "Install beside what is there." },
    { id: "msi", name: "Remove old MSI versions (2016 and older)", description: "Old Visio too." },
    { id: "c2r", name: "Remove the installed Click-to-Run Office", description: "All of it." },
    { id: "both", name: "Remove both", description: "Both." },
  ],
  maxLanguages: 10,
  defaultKmsPort: 1688,
  feedAsOf: "2026-12-07T00:00:00Z",
  feedStale: false,
};

function officeJob(total: number): Job {
  return job("j9", "Install Office", { kind: "software", scriptId: null, shell: "powershell", argCount: 1, canViewArguments: true, timeoutSeconds: 14400, body: "", total });
}

function routes(devices: Device[], extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(TECHNICIAN),
    "GET /software/office/options": ok(OPTIONS),
    "GET /devices": ok({ items: devices }),
    "GET /software/catalog": ok({ items: [] }),
    "GET /software/office/deployments": ok({ items: [] }),
    "GET /jobs": ok({ items: [] }),
    "GET /devices/:id": ok(devices[0]),
    "GET /devices/:id/inventory": ok({ inventory: inventory({ packageManager: "windows" }), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/software": ok({ items: [] }),
    "POST /jobs/software/office-check": (r: { body: unknown }) => ok({ devices: (r.body as { deviceIds: string[] }).deviceIds.map((id) => ({ deviceId: id, name: devices.find((d) => d.id === id)?.name, allowed: true })) }),
    "POST /jobs/software": (r: { body: unknown }) => ({ status: 201, body: officeJob((r.body as { deviceIds: string[] }).deviceIds.length) }),
    "GET /jobs/:id": ok({ ...officeJob(1), runs: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

async function open() {
  const user = userEvent.setup();
  await user.click(await screen.findByRole("button", { name: "Install Office" }));
  const dialog = await screen.findByRole("dialog", { name: "Install Microsoft Office" });
  await within(dialog).findByRole("radio", { name: /^Microsoft 365 Apps\s*Subscription/ });
  return { user, dialog };
}
const next = (user: ReturnType<typeof userEvent.setup>, dialog: HTMLElement) => user.click(within(dialog).getByRole("button", { name: "Next" }));

describe("Install Office button", () => {
  it("is on the Software page's Microsoft Office tab, and not in its header, the catalog or Jobs", async () => {
    installFakeApi(routes([WIN11], { "GET /software/catalog": ok({ items: [] }) }));
    const a = renderApp("/jobs");
    await screen.findByText(/No jobs yet/);
    expect(screen.queryByRole("button", { name: "Install Office" })).not.toBeInTheDocument();
    a.unmount();
    const b = renderApp("/software");
    await screen.findByText("The catalog is empty");
    expect(screen.queryByRole("button", { name: "Install Office" })).not.toBeInTheDocument();
    b.unmount();
    renderApp("/software?tab=office");
    expect(await screen.findByRole("button", { name: "Install Office" })).toBeInTheDocument();
  });

  it("is on a Windows device's Software tab only", async () => {
    installFakeApi(routes([WIN11]));
    renderApp("/devices/d1?tab=software");
    const office = await screen.findByRole("button", { name: "Install Office" });
    const software = screen.getByRole("button", { name: "Install software" });
    // After "Install software", in the same group and the same look.
    expect(software.compareDocumentPosition(office) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(office.parentElement).toBe(software.parentElement);
    expect(office.className).toBe(software.className);
  });

  it("is not offered without software.manage", async () => {
    installFakeApi({ ...routes([WIN11]), ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "job.view"] })) });
    renderApp("/jobs");
    await screen.findByText(/No jobs yet/);
    expect(screen.queryByRole("button", { name: "Install Office" })).not.toBeInTheDocument();
  });
});

describe("the wizard", () => {
  it("installs Microsoft 365 on a chosen computer, step by step", async () => {
    const server = installFakeApi(routes([WIN11, SRV19, device("d3", "WEB-01", LINUX)]));
    renderApp("/software?tab=office");
    const { user, dialog } = await open();

    // Step 1: edition. Computers are chosen here; Linux is not listed.
    expect(within(dialog).getByRole("button", { name: /Edition/ })).toHaveAttribute("aria-current", "step");
    await next(user, dialog);
    expect(await within(dialog).findByText("Choose at least one computer.")).toBeInTheDocument();
    const list = within(dialog).getByRole("list", { name: "Devices" });
    expect(within(list).getAllByRole("checkbox")).toHaveLength(2);
    await user.click(within(list).getByRole("checkbox", { name: /FRONT-DESK/ }));
    await user.selectOptions(within(dialog).getByLabelText("Version"), "16.0.20527.20150");
    expect(within(dialog).getByText(/November 2026/)).toBeInTheDocument();
    await next(user, dialog);

    // Step 2: languages, architecture, apps.
    expect(await within(dialog).findByRole("radio", { name: /^64-bit/ })).toBeChecked();
    await user.click(within(dialog).getByRole("checkbox", { name: "French (France)" }));
    await user.click(within(dialog).getByRole("button", { name: "Make first" }));
    await user.click(within(dialog).getByRole("checkbox", { name: "Teams" }));
    await next(user, dialog);

    // Step 3: Microsoft 365 has nothing to enter.
    expect(within(dialog).getByText(/Users sign in with their Microsoft 365 account/)).toBeInTheDocument();
    expect(within(dialog).queryByLabelText("KMS host")).not.toBeInTheDocument();
    await user.click(within(dialog).getByRole("checkbox", { name: /Shared computer activation/ }));
    await next(user, dialog);

    // Step 4: older Office.
    await user.click(within(dialog).getByRole("radio", { name: /Remove the installed Click-to-Run Office/ }));
    await next(user, dialog);

    // Step 5: saving the choices is optional and off by default.
    expect(within(dialog).getByRole("checkbox", { name: /Save these choices/ })).not.toBeChecked();
    await next(user, dialog);

    // Step 6: review needs the licence accepted.
    expect(await within(dialog).findByText("Can install")).toBeInTheDocument();
    expect(within(dialog).getByText(/about 3 GB/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Install on 1 computer" }));
    expect(within(dialog).getByText("Accept Microsoft's licence terms to install.")).toBeInTheDocument();
    expect(server.callsTo("POST /jobs/software")).toHaveLength(0);
    await user.click(within(dialog).getByRole("checkbox", { name: /I accept Microsoft's licence terms/ }));
    await user.click(within(dialog).getByRole("button", { name: "Install on 1 computer" }));
    await waitFor(() => expect(location()).toBe("/jobs/j9"));
    expect(server.call("POST /jobs/software").body).toMatchObject({
      deviceIds: ["d1"],
      manager: "office",
      action: "install",
      package: "O365ProPlusRetail",
      timeoutSeconds: 14400,
      office: {
        products: ["O365ProPlusRetail"],
        channel: "Current",
        version: "16.0.20527.20150",
        edition: "64",
        languages: ["fr-fr", "en-us"],
        excludeApps: ["Teams"],
        removeOld: "c2r",
        shared: true,
        activation: { mode: "signin" },
        acceptEula: true,
      },
    });
  });

  it("asks for KMS only for a volume edition, and checks the host and port", async () => {
    const server = installFakeApi(routes([WIN11]));
    renderApp("/devices/d1?tab=software");
    const { user, dialog } = await open();
    // The computer is fixed: no picker.
    expect(within(dialog).queryByRole("list", { name: "Devices" })).not.toBeInTheDocument();
    await user.click(within(dialog).getByRole("radio", { name: /Office LTSC 2024/ }));
    expect(within(dialog).getByText("Long-term (2024)")).toBeInTheDocument();
    expect(within(dialog).queryByRole("checkbox", { name: /EEA or Switzerland/ })).not.toBeInTheDocument();
    await user.selectOptions(within(dialog).getByLabelText("Visio"), "VisioPro2024Volume");
    await next(user, dialog);
    await next(user, dialog);

    expect(within(dialog).getByRole("radio", { name: /Find it automatically/ })).toBeChecked();
    expect(within(dialog).queryByRole("checkbox", { name: /Shared computer activation/ })).not.toBeInTheDocument();
    await user.click(within(dialog).getByRole("radio", { name: /Use this KMS host/ }));
    await next(user, dialog);
    expect(await within(dialog).findByText("Type the KMS host, or choose to find it automatically.")).toBeInTheDocument();
    await user.type(within(dialog).getByLabelText("KMS host"), "https://kms.example.com/x");
    await next(user, dialog);
    expect(await within(dialog).findByText("Type the host name only, without http:// or a path.")).toBeInTheDocument();
    await user.clear(within(dialog).getByLabelText("KMS host"));
    await user.type(within(dialog).getByLabelText("KMS host"), "kms.example.com");
    await user.type(within(dialog).getByLabelText("Port"), "70000");
    await next(user, dialog);
    expect(await within(dialog).findByText("Use a port from 1 to 65535.")).toBeInTheDocument();
    await user.clear(within(dialog).getByLabelText("Port"));
    await user.type(within(dialog).getByLabelText("Port"), "1689");
    await next(user, dialog);
    await next(user, dialog);
    await next(user, dialog);

    await user.click(await within(dialog).findByRole("checkbox", { name: /I accept/ }));
    await user.click(within(dialog).getByRole("button", { name: "Install Office" }));
    await waitFor(() => expect(location()).toBe("/jobs/j9"));
    expect(server.call("POST /jobs/software").body).toMatchObject({
      deviceIds: ["d1"],
      package: "ProPlus2024Volume",
      office: { products: ["ProPlus2024Volume", "VisioPro2024Volume"], channel: "PerpetualVL2024", activation: { mode: "kms", kmsHost: "kms.example.com", kmsPort: 1689 } },
    });
  });

  it("offers the EEA option on Microsoft 365 and sends it", async () => {
    const server = installFakeApi(routes([WIN11]));
    renderApp("/devices/d1?tab=software");
    const { user, dialog } = await open();
    await user.click(within(dialog).getByRole("checkbox", { name: /EEA or Switzerland/ }));
    await user.click(within(dialog).getByRole("radio", { name: "Microsoft 365 Apps for business" }));
    for (let i = 0; i < 5; i++) await next(user, dialog);
    await user.click(await within(dialog).findByRole("checkbox", { name: /I accept/ }));
    await user.click(within(dialog).getByRole("button", { name: "Install Office" }));
    await waitFor(() => expect(location()).toBe("/jobs/j9"));
    expect(server.call("POST /jobs/software").body).toMatchObject({ package: "O365BusinessRetail", office: { eea: true, products: ["O365BusinessRetail"] } });
  });

  it("shows the uploaded Office Deployment Tool choice only when the organization has one, and sends it", async () => {
    const odt = { id: "p1", organizationId: "o1", name: "ODT", identifier: "Office Deployment Tool", source: "private", enabled: true, officeOdt: true, installerType: "exe" };
    const server = installFakeApi(routes([WIN11], { "GET /software/catalog": ok({ items: [odt] }) }));
    renderApp("/devices/d1?tab=software");
    const { user, dialog } = await open();
    for (let i = 0; i < 5; i++) await next(user, dialog);
    const choice = await within(dialog).findByRole("checkbox", { name: /Use the uploaded Office Deployment Tool/ });
    expect(choice).not.toBeChecked();
    expect(within(dialog).getByText("Microsoft's download, then the uploaded tool if that fails")).toBeInTheDocument();
    await user.click(choice);
    expect(within(dialog).getByText("The uploaded Office Deployment Tool")).toBeInTheDocument();
    await user.click(within(dialog).getByRole("checkbox", { name: /I accept/ }));
    await user.click(within(dialog).getByRole("button", { name: "Install Office" }));
    await waitFor(() => expect(location()).toBe("/jobs/j9"));
    expect(server.call("POST /jobs/software").body).toMatchObject({ office: { odtSource: "uploaded" } });
  });

  it("does not offer the uploaded tool when none is uploaded", async () => {
    installFakeApi(routes([WIN11]));
    renderApp("/devices/d1?tab=software");
    const { user, dialog } = await open();
    for (let i = 0; i < 5; i++) await next(user, dialog);
    await within(dialog).findByRole("checkbox", { name: /I accept/ });
    expect(within(dialog).queryByRole("checkbox", { name: /Use the uploaded Office Deployment Tool/ })).not.toBeInTheDocument();
  });

  it("shows refused computers with the reason, blocks the install and can leave them out", async () => {
    const check = (r: { body: unknown }) => {
      const ids = (r.body as { deviceIds: string[] }).deviceIds;
      return ok({
        devices: ids.map((id) =>
          id === "d2"
            ? { deviceId: id, name: "HQ-SRV19", allowed: false, reason: "Office LTSC 2024 is not supported on Windows Server 2019; use Windows 11 or choose Office LTSC 2021." }
            : { deviceId: id, name: "FRONT-DESK", allowed: true, note: "Windows 10 support ended on 14 October 2025." },
        ),
      });
    };
    const server = installFakeApi(routes([WIN11, SRV19], { "POST /jobs/software/office-check": check }));
    renderApp("/software?tab=office");
    const { user, dialog } = await open();
    await user.click(within(dialog).getByRole("checkbox", { name: "All" }));
    for (let i = 0; i < 5; i++) await next(user, dialog);

    expect(await within(dialog).findByText(/not supported on Windows Server 2019/)).toBeInTheDocument();
    expect(within(dialog).getByText("Refused")).toBeInTheDocument();
    expect(within(dialog).getByText("Allowed, with a note")).toBeInTheDocument();
    expect(within(dialog).getByText(/1 computer cannot take this Office/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("checkbox", { name: /I accept/ }));
    expect(within(dialog).getByRole("button", { name: "Install on 2 computers" })).toBeDisabled();
    expect(server.callsTo("POST /jobs/software")).toHaveLength(0);

    await user.click(within(dialog).getByRole("button", { name: "Leave out that computer" }));
    await waitFor(() => expect(within(dialog).getByRole("button", { name: "Install on 1 computer" })).toBeEnabled());
    await user.click(within(dialog).getByRole("button", { name: "Install on 1 computer" }));
    await waitFor(() => expect(location()).toBe("/jobs/j9"));
    expect(server.call("POST /jobs/software").body).toMatchObject({ deviceIds: ["d1"] });
  });

  it("shows what the server refuses on the review page", async () => {
    installFakeApi(
      routes([WIN11], {
        "POST /jobs/software/office-check": fail(422, "validation_failed", "Check the highlighted fields.", { "office.version": "That build is not in the release list for this channel; choose Newest or a listed build." }),
      }),
    );
    renderApp("/devices/d1?tab=software");
    const { user, dialog } = await open();
    for (let i = 0; i < 5; i++) await next(user, dialog);
    expect(await within(dialog).findByText(/Check the highlighted fields|release list/)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Install Office" })).toBeDisabled();
  });

  it("holds the languages to the add-ons and the limit, and goes back without losing choices", async () => {
    installFakeApi(routes([WIN11]));
    renderApp("/devices/d1?tab=software");
    const { user, dialog } = await open();
    await user.selectOptions(within(dialog).getByLabelText("Visio"), "VisioProRetail");
    await next(user, dialog);
    expect(within(dialog).getByRole("checkbox", { name: /Arabic/ })).toBeDisabled();
    await user.click(within(dialog).getByRole("button", { name: "Remove English (United States)" }));
    await next(user, dialog);
    expect(await within(dialog).findByText("Choose at least one language.")).toBeInTheDocument();
    await user.click(within(dialog).getByRole("checkbox", { name: "French (France)" }));
    await user.type(within(dialog).getByRole("searchbox", { name: "Find a language" }), "zzz{Enter}");
    // Enter in the search box does not advance the wizard.
    expect(within(dialog).getByText(/No language matches/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Back" }));
    expect(within(dialog).getByLabelText("Visio")).toHaveValue("VisioProRetail");
  });

  it("advances with Enter and explains an unavailable build list", async () => {
    installFakeApi(routes([WIN11]));
    renderApp("/devices/d1?tab=software");
    const { user, dialog } = await open();
    await user.selectOptions(within(dialog).getByLabelText("Update channel"), "MonthlyEnterprise");
    expect(within(dialog).getByLabelText("Version")).toBeDisabled();
    expect(within(dialog).getByText(/list of builds is not available/)).toBeInTheDocument();
    await user.click(within(dialog).getByRole("radio", { name: /^Microsoft 365 Apps\s*Subscription/ }));
    await user.keyboard("{Enter}");
    expect(await within(dialog).findByRole("button", { name: /Languages/ })).toHaveAttribute("aria-current", "step");
  });
});

describe("Office text helpers", () => {
  it("checks a KMS host", () => {
    expect(kmsHostProblem("")).toBe("");
    expect(kmsHostProblem("kms.example.com")).toBe("");
    expect(kmsHostProblem("10.0.0.5")).toBe("");
    expect(kmsHostProblem("http://kms")).toMatch(/without http/);
    expect(kmsHostProblem("kms:1688")).toMatch(/Port box/);
    expect(kmsHostProblem("-kms")).toMatch(/starting with a letter or digit/);
    expect(kmsHostProblem(".kms")).toMatch(/starting with a letter or digit/);
    expect(kmsHostProblem("a".repeat(254))).toMatch(/253/);
  });

  it("checks a KMS port", () => {
    expect(kmsPortProblem("")).toBe("");
    expect(kmsPortProblem("1688")).toBe("");
    expect(kmsPortProblem("0")).not.toBe("");
    expect(kmsPortProblem("65536")).not.toBe("");
    expect(kmsPortProblem("12a")).not.toBe("");
  });

  it("builds a request without KMS details for DNS discovery and without EEA outside Microsoft 365", () => {
    const c = { ...defaultChoices(OPTIONS, "ltsc2024"), eea: true, shared: true, kmsHost: "kms.example.com", kmsPort: "1689" };
    const r = buildRequest(c, OPTIONS, true);
    expect(r.activation).toEqual({ mode: "kms" });
    expect(r.eea).toBeUndefined();
    expect(r.shared).toBeUndefined();
    expect(buildRequest({ ...c, kmsCustom: true }, OPTIONS, false).activation).toEqual({ mode: "kms", kmsHost: "kms.example.com", kmsPort: 1689 });
  });
});
