import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Device, Job, OfficeOptions, Package } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, job, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { channelsFor, installedProductIds, officePrograms, officeSummary } from "./deviceOfficeText";

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const WIN11 = device("d1", "FRONT-DESK", { agent: AGENT, canManageSoftware: true });
const MANAGER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "software.view", "software.manage", "job.view", "job.manage"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "software.view", "job.view"] });

const M365: Package[] = [
  { name: "Microsoft 365 Apps for enterprise - en-us", version: "16.0.20625.20174", arch: "x64", publisher: "Microsoft Corporation" },
  { name: "Microsoft 365 - en-us Language Pack", version: "1", arch: "x64" },
  { name: "7-Zip 24.08", version: "24.08", arch: "x64" },
];
const LTSC: Package[] = [
  { name: "Microsoft Office LTSC Professional Plus 2024 - en-us", version: "16.0.17932.20500", arch: "x64" },
  { name: "Microsoft Visio LTSC Professional 2024 - en-us", version: "16.0.17932.20500", arch: "x64" },
];

const OPTIONS = {
  products: [
    { id: "O365ProPlusRetail", name: "Microsoft 365 Apps for enterprise", family: "m365", role: "suite", licensing: "signin" },
    { id: "ProPlus2024Volume", name: "Office LTSC Professional Plus 2024", family: "ltsc2024", role: "suite", licensing: "volume" },
    { id: "VisioPro2024Volume", name: "Visio LTSC Professional 2024", family: "ltsc2024", role: "visio", licensing: "volume" },
  ],
  channels: [
    { id: "Current", name: "Current", description: "", families: ["m365"], builds: [] },
    { id: "MonthlyEnterprise", name: "Monthly Enterprise", description: "", families: ["m365"], builds: [] },
    { id: "PerpetualVL2024", name: "Long-term (2024)", description: "", families: ["ltsc2024"], builds: [] },
  ],
} as unknown as OfficeOptions;

function routes(packages: Package[], session = MANAGER, d: Device = WIN11) {
  return {
    ...baseRoutes(session),
    "GET /software/office/options": ok(OPTIONS),
    "GET /devices": ok({ items: [d] }),
    "GET /jobs": ok({ items: [] }),
    "GET /devices/:id": ok(d),
    "GET /devices/:id/inventory": ok({ inventory: inventory({ packageManager: "windows" }), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/software": ok({ items: packages }),
    "POST /jobs/software": { status: 201, body: job("j7", "Update Office", { kind: "software", scriptId: null, shell: "powershell", argCount: 1, canViewArguments: true, timeoutSeconds: 14400, body: "", total: 1 }) as Job },
    "GET /jobs/:id": ok({ ...job("j7", "Update Office", {}), runs: [] }),
  } as Parameters<typeof installFakeApi>[0];
}

describe("what the row reads from the programs list", () => {
  it("finds the Click-to-Run Office programs and names them", () => {
    const p = officePrograms(M365);
    expect(p.map((x) => x.name)).toEqual(["Microsoft 365 Apps for enterprise - en-us"]);
    expect(officeSummary(officePrograms(LTSC))).toEqual({ title: "Microsoft Office LTSC Professional Plus 2024, Microsoft Visio LTSC Professional 2024", version: "16.0.17932.20500", bits: "64-bit" });
    expect(officeSummary(p)).toEqual({ title: "Microsoft 365 Apps for enterprise", version: "16.0.20625.20174", bits: "64-bit" });
    expect(officePrograms([{ name: "7-Zip", version: "1", arch: "x64" }])).toEqual([]);
  });

  it("matches installed programs to product IDs and offers only the family's channels", () => {
    expect(installedProductIds(officePrograms(M365), OPTIONS)).toEqual(["O365ProPlusRetail"]);
    expect(installedProductIds(officePrograms(LTSC), OPTIONS)).toEqual(["ProPlus2024Volume", "VisioPro2024Volume"]);
    expect(channelsFor(["O365ProPlusRetail"], OPTIONS).map((c) => c.id)).toEqual(["Current", "MonthlyEnterprise"]);
    expect(channelsFor(installedProductIds(LTSC, OPTIONS), OPTIONS).map((c) => c.id)).toEqual(["PerpetualVL2024"]);
    expect(channelsFor([], OPTIONS)).toEqual([]);
  });
});

describe("the Office row", () => {
  it("is not there when no Office is installed, or without software.manage", async () => {
    installFakeApi(routes([{ name: "7-Zip", version: "24", arch: "x64" }]));
    renderApp("/devices/d1?tab=software");
    await screen.findByText("7-Zip");
    expect(screen.queryByRole("button", { name: /Office actions/ })).not.toBeInTheDocument();
  });

  it("is not offered to someone who cannot manage software", async () => {
    installFakeApi(routes(M365, VIEWER, { ...WIN11, canManageSoftware: false }));
    renderApp("/devices/d1?tab=software");
    await screen.findByText("7-Zip 24.08");
    expect(screen.queryByRole("button", { name: /Office actions/ })).not.toBeInTheDocument();
  });

  it("updates Office: the licence is asked for, then the job is made without any step-up", async () => {
    const server = installFakeApi(routes(M365));
    renderApp("/devices/d1?tab=software");
    const user = userEvent.setup();
    expect(await screen.findByText("Microsoft 365 Apps for enterprise")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Office actions" }));
    expect(screen.getAllByRole("menuitem").map((i) => i.textContent)).toEqual(["Update", "Repair", "Change channel…", "Uninstall"]);
    await user.click(screen.getByRole("menuitem", { name: "Update" }));
    const dialog = await screen.findByRole("dialog", { name: "Update Office on FRONT-DESK" });
    await user.click(within(dialog).getByRole("button", { name: "Update" }));
    expect(within(dialog).getByText("Accept Microsoft's licence terms to continue.")).toBeInTheDocument();
    expect(server.callsTo("POST /jobs/software")).toHaveLength(0);
    await user.click(within(dialog).getByRole("checkbox", { name: /licence terms/ }));
    await user.click(within(dialog).getByRole("button", { name: "Update" }));
    await waitFor(() => expect(screen.getByTestId("location").textContent).toBe("/jobs/j7"));
    expect(server.call("POST /jobs/software").body).toMatchObject({
      deviceIds: ["d1"],
      manager: "office",
      action: "update",
      package: "Office",
      office: { products: [], closeApps: false, acceptEula: true },
    });
  });

  it("repairs and uninstalls without a licence step, closing apps only when asked", async () => {
    const server = installFakeApi(routes(M365));
    renderApp("/devices/d1?tab=software");
    const user = userEvent.setup();
    await screen.findByText("Microsoft 365 Apps for enterprise");
    await user.click(screen.getByRole("button", { name: "Office actions" }));
    await user.click(screen.getByRole("menuitem", { name: "Uninstall" }));
    const dialog = await screen.findByRole("dialog", { name: "Uninstall Office on FRONT-DESK" });
    expect(within(dialog).queryByRole("checkbox", { name: /licence terms/ })).not.toBeInTheDocument();
    expect(within(dialog).getByRole("checkbox", { name: /Close open Office apps/ })).not.toBeChecked();
    await user.click(within(dialog).getByRole("checkbox", { name: /Close open Office apps/ }));
    await user.click(within(dialog).getByRole("button", { name: "Uninstall" }));
    await waitFor(() => expect(server.callsTo("POST /jobs/software")).toHaveLength(1));
    expect(server.call("POST /jobs/software").body).toMatchObject({ action: "uninstall", office: { products: [], closeApps: true } });
  });

  it("changes the channel to one of the installed Office's own family", async () => {
    const server = installFakeApi(routes(M365));
    renderApp("/devices/d1?tab=software");
    const user = userEvent.setup();
    await screen.findByText("Microsoft 365 Apps for enterprise");
    await user.click(screen.getByRole("button", { name: "Office actions" }));
    await user.click(screen.getByRole("menuitem", { name: "Change channel…" }));
    const dialog = await screen.findByRole("dialog", { name: "Change channel Office on FRONT-DESK" });
    const select = await within(dialog).findByLabelText("Channel");
    expect(within(select).getAllByRole("option").map((o) => o.textContent)).toEqual(["Current", "Monthly Enterprise"]);
    await user.selectOptions(select, "MonthlyEnterprise");
    await user.click(within(dialog).getByRole("checkbox", { name: /licence terms/ }));
    await user.click(within(dialog).getByRole("button", { name: "Change channel" }));
    await waitFor(() => expect(server.callsTo("POST /jobs/software")).toHaveLength(1));
    expect(server.call("POST /jobs/software").body).toMatchObject({
      action: "change_channel",
      package: "O365ProPlusRetail",
      office: { products: ["O365ProPlusRetail"], channel: "MonthlyEnterprise", acceptEula: true },
    });
  });
});
