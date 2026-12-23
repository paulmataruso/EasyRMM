import { describe, expect, it } from "vitest";
import { fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { CatalogEntry } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { renderApp } from "../../test/render";
import { formatBytes, hasPackageExtension, MAX_PACKAGE_BYTES, packageFileProblem } from "./softwareCatalogText";

const MANAGER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "software.view", "software.manage"] });
const ORG = "22222222-2222-4222-8222-222222222222";
const SHA = "ab".repeat(32);
const SITE = "33333333-3333-4333-8333-333333333333";

const PRIVATE: CatalogEntry = {
  id: "55555555-5555-4555-8555-555555555555",
  organizationId: ORG,
  name: "Acme Agent",
  identifier: "acme-agent",
  source: "private",
  versionConstraint: "1.0",
  installCommand: "",
  uninstallCommand: "",
  notes: "",
  enabled: true,
  fileSize: 12_582_912,
  sha256: SHA,
  installerType: "deb",
  createdAt: "2026-11-28T10:00:00Z",
  updatedAt: "2026-11-28T10:00:00Z",
};

function routes(extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(MANAGER),
    "GET /organizations": ok({ items: [{ id: ORG, name: "Acme" }] }),
    "GET /software/catalog": ok({ items: [PRIVATE] }),
    "GET /software/policies": ok({ items: [] }),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("private packages", () => {
  it("shows a private package with its badge, size and download", async () => {
    installFakeApi(routes());
    renderApp("/software");
    expect(await screen.findByText("Private")).toBeInTheDocument();
    expect(screen.getByText(/12\.0 MB/)).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Download Acme Agent" })).toHaveAttribute("href", expect.stringContaining(`/software/packages/${PRIVATE.id}/download`));
  });

  it("shows the file's size and SHA-256 in the detail", async () => {
    const user = userEvent.setup();
    installFakeApi(routes());
    renderApp("/software");
    await user.click(await screen.findByRole("button", { name: "Edit Acme Agent" }));
    const dialog = await screen.findByRole("dialog", { name: "Edit Acme Agent" });
    expect(within(dialog).getByText(SHA)).toBeInTheDocument();
    expect(within(dialog).getByText(/12\.0 MB/)).toBeInTheDocument();
    // The source of a private package is not editable.
    expect(within(dialog).queryByLabelText(/Source/)).not.toBeInTheDocument();
  });

  it("uploads a file with its details as a multipart form", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ "POST /software/packages": ok(PRIVATE) }));
    renderApp("/software");
    await user.click(await screen.findByRole("button", { name: "Upload package" }));
    const dialog = await screen.findByRole("dialog", { name: "Upload package" });
    await user.selectOptions(within(dialog).getByLabelText(/Organization/), ORG);
    await user.upload(within(dialog).getByLabelText(/Installer file/), new File(["!<arch>\n"], "acme-agent_1.0_amd64.deb"));
    expect(within(dialog).getByLabelText(/^Name/)).toHaveValue("acme-agent_1.0_amd64");
    await user.type(within(dialog).getByLabelText(/Program name/), "acme-agent");
    await user.type(within(dialog).getByLabelText("Version"), "1.0");
    await user.click(within(dialog).getByRole("button", { name: "Upload" }));
    await waitFor(() => expect(server.callsTo("POST /software/packages")).toHaveLength(1));
    const form = server.call("POST /software/packages").body as FormData;
    expect(form).toBeInstanceOf(FormData);
    // The details come before the file, so the server can check the file as it arrives.
    expect([...form.keys()]).toEqual(["metadata", "file"]);
    const meta = JSON.parse(await (form.get("metadata") as Blob).text());
    expect(meta).toMatchObject({ organizationId: ORG, name: "acme-agent_1.0_amd64", identifier: "acme-agent", version: "1.0" });
    expect((form.get("file") as File).name).toBe("acme-agent_1.0_amd64.deb");
  });

  it("flags an .exe as the Office Deployment Tool, and offers that only for an .exe", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ "POST /software/packages": ok(PRIVATE) }));
    renderApp("/software");
    await user.click(await screen.findByRole("button", { name: "Upload package" }));
    const dialog = await screen.findByRole("dialog", { name: "Upload package" });
    await user.selectOptions(within(dialog).getByLabelText(/Organization/), ORG);
    await user.upload(within(dialog).getByLabelText(/Installer file/), new File(["!<arch>\n"], "a.deb"));
    expect(within(dialog).queryByRole("checkbox", { name: /Office Deployment Tool/ })).not.toBeInTheDocument();
    await user.upload(within(dialog).getByLabelText(/Installer file/), new File(["MZ"], "officedeploymenttool_1.exe"));
    await user.click(await within(dialog).findByRole("checkbox", { name: /This is the Office Deployment Tool/ }));
    expect(within(dialog).getByLabelText(/Program name/)).toHaveValue("Office Deployment Tool");
    await user.click(within(dialog).getByRole("button", { name: "Upload" }));
    await waitFor(() => expect(server.callsTo("POST /software/packages")).toHaveLength(1));
    const meta = JSON.parse(await ((server.call("POST /software/packages").body as FormData).get("metadata") as Blob).text());
    expect(meta).toMatchObject({ organizationId: ORG, officeOdt: true });
  });

  it("refuses a file that is not an installer before sending it", async () => {
    const user = userEvent.setup({ applyAccept: false });
    const server = installFakeApi(routes({ "POST /software/packages": ok(PRIVATE) }));
    renderApp("/software");
    await user.click(await screen.findByRole("button", { name: "Upload package" }));
    const dialog = await screen.findByRole("dialog", { name: "Upload package" });
    await user.upload(within(dialog).getByLabelText(/Installer file/), new File(["x"], "notes.zip"));
    expect(await within(dialog).findByText("Choose an .msi, .msix, .exe, .deb or .rpm file.")).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Upload" })).toBeDisabled();
    expect(server.callsTo("POST /software/packages")).toHaveLength(0);
  });

  it("deletes a private package through the package route", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ "DELETE /software/packages/:id": { status: 204 } }));
    renderApp("/software");
    await user.click(await screen.findByRole("button", { name: "Delete Acme Agent" }));
    expect(await screen.findByText(/its uploaded file/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(server.callsTo("DELETE /software/packages/:id")).toHaveLength(1));
    expect(server.call("DELETE /software/packages/:id").params.id).toBe(PRIVATE.id);
  });

  it("deploys to a site and names the devices left out", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes({
        "GET /sites": ok({ items: [{ id: SITE, organizationId: ORG, name: "HQ" }] }),
        "GET /devices": ok({ items: [] }),
        [`POST /software/packages/:id/deploy`]: ok({ jobs: ["j1"], devices: 2, skipped: [{ deviceId: "d9", name: "win-01", reason: "unsupported_platform" }] }),
      }),
    );
    renderApp("/software");
    await user.click(await screen.findByRole("button", { name: "Deploy Acme Agent" }));
    const dialog = await screen.findByRole("dialog", { name: "Deploy Acme Agent" });
    await user.selectOptions(within(dialog).getByLabelText("To"), "site");
    await user.selectOptions(await within(dialog).findByLabelText("Site"), SITE);
    await user.click(within(dialog).getByRole("button", { name: "Install" }));
    expect(await within(dialog).findByText("Started on 2 devices.")).toBeInTheDocument();
    expect(within(dialog).getByText("Unsupported platform")).toBeInTheDocument();
    expect(server.call("POST /software/packages/:id/deploy").body).toMatchObject({ action: "install", siteId: SITE });
  });

  it("schedules a deployment as a task of the uploaded package", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes({
        "GET /sites": ok({ items: [{ id: SITE, organizationId: ORG, name: "HQ" }] }),
        "POST /scheduled-tasks": ok({ id: "t1", name: "Install Acme Agent" }),
      }),
    );
    renderApp("/software");
    await user.click(await screen.findByRole("button", { name: "Deploy Acme Agent" }));
    const dialog = await screen.findByRole("dialog", { name: "Deploy Acme Agent" });
    await user.selectOptions(within(dialog).getByLabelText("To"), "site");
    await user.selectOptions(await within(dialog).findByLabelText("Site"), SITE);
    await user.click(within(dialog).getByRole("radio", { name: "Once, at a chosen time" }));
    fireEvent.change(within(dialog).getByLabelText(/^Date/), { target: { value: "2027-01-05" } });
    await user.click(within(dialog).getByRole("button", { name: "Schedule" }));
    expect(await within(dialog).findByRole("link", { name: "Install Acme Agent" })).toBeInTheDocument();
    expect(server.call("POST /scheduled-tasks").body).toMatchObject({
      siteId: SITE,
      stepKind: "software",
      step: { software: { manager: "private", packageId: PRIVATE.id, sha256: SHA, installerType: "deb" } },
      schedule: { kind: "once", date: "2027-01-05" },
    });
  });

  it("shows where a package is, device by device", async () => {
    const user = userEvent.setup();
    installFakeApi(
      routes({
        "GET /software/packages/:id/deployments": ok({
          items: [
            { deviceId: "d1", deviceName: "web-01", siteName: "HQ", status: "failed", action: "install", exitCode: 1603, jobId: "j1", createdAt: "2026-12-01T10:00:00Z", finishedAt: null },
            { deviceId: "d2", deviceName: "web-02", siteName: "HQ", status: "unavailable", action: "install", exitCode: null, jobId: "j1", createdAt: "2026-12-01T10:00:00Z", finishedAt: null },
          ],
        }),
      }),
    );
    renderApp("/software");
    await user.click(await screen.findByRole("button", { name: "Results for Acme Agent" }));
    const dialog = await screen.findByRole("dialog", { name: "Where Acme Agent is" });
    expect(await within(dialog).findByText("Failed")).toBeInTheDocument();
    expect(within(dialog).getByText("1603")).toBeInTheDocument();
    expect(within(dialog).getByText("Unavailable (offline)")).toBeInTheDocument();
    expect(within(dialog).getByRole("link", { name: "Open the job on web-01" })).toHaveAttribute("href", "/jobs/j1");
  });

  it("sends an .exe's install settings and shows who signed it", async () => {
    const user = userEvent.setup();
    const signed: CatalogEntry = { ...PRIVATE, installerType: "exe", identifier: "Setup", signerState: "signed", signerName: "Acme Ltd" };
    const server = installFakeApi(routes({ "GET /software/catalog": ok({ items: [signed] }), "PUT /software/catalog/:id": ok(signed) }));
    renderApp("/software");
    await user.click(await screen.findByRole("button", { name: "Edit Acme Agent" }));
    const dialog = await screen.findByRole("dialog", { name: "Edit Acme Agent" });
    expect(within(dialog).getByText(/Signed by Acme Ltd/)).toBeInTheDocument();
    await user.type(within(dialog).getByLabelText("Silent install arguments"), "/VERYSILENT");
    await user.selectOptions(within(dialog).getByLabelText("Installed when"), "file");
    await user.type(within(dialog).getByLabelText(/File path/), "C:\\a.exe");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PUT /software/catalog/:id")).toHaveLength(1));
    expect(server.call("PUT /software/catalog/:id").body).toMatchObject({ installArgs: "/VERYSILENT", detectKind: "file", detectValue: "C:\\a.exe" });
  });
});

describe("package file checks", () => {
  it("knows the installer extensions", () => {
    for (const n of ["a.msi", "A.EXE", "b_1.deb", "c.x86_64.rpm"]) expect(hasPackageExtension(n)).toBe(true);
    for (const n of ["a.zip", "msi", "a.msi.txt", "script.sh"]) expect(hasPackageExtension(n)).toBe(false);
  });

  it("holds files to the size limit", () => {
    expect(packageFileProblem({ name: "a.msi", size: 1 })).toBeNull();
    expect(packageFileProblem({ name: "a.msi", size: MAX_PACKAGE_BYTES })).toBeNull();
    expect(packageFileProblem({ name: "a.msi", size: MAX_PACKAGE_BYTES + 1 })).toMatch(/500 MB/);
    expect(packageFileProblem({ name: "a.msi", size: 0 })).toMatch(/empty/);
    expect(packageFileProblem({ name: "a.zip", size: 10 })).toMatch(/\.msi/);
  });

  it("writes sizes", () => {
    expect(formatBytes(512)).toBe("512 B");
    expect(formatBytes(1536)).toBe("1.5 KB");
    expect(formatBytes(12_582_912)).toBe("12.0 MB");
    expect(formatBytes(3 * 1024 ** 3)).toBe("3.0 GB");
  });
});
