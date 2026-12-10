import { describe, expect, it } from "vitest";
import { fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceRole, DeviceRoles } from "../../../../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../../../../test/fakeApi";
import { device, history, inventory, metrics } from "../../../../../test/fixtures";
import { renderApp } from "../../../../../test/render";
import type { BackupPolicyView, CaBackup, RestorePreview } from "./backupTypes";
import type { CaStatus } from "./types";

// The Backups view of the CA role (ADR-0103): the list, the keystore note, the policy form and the restore.

const AGENT = {
  version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null,
};
const SERVER = device("d1", "CA1", { platform: "windows", osDescription: "Windows Server 2025", agent: AGENT });
const ROLES: DeviceRoles = { known: true, reportedAt: "2026-11-26T10:00:00Z", roles: [{ name: "certificate_authority", state: "present", module: "certificate_authority", label: "Certificate authority", enabled: true } as DeviceRole] };
const STATUS: CaStatus = {
  caName: "Corp CA", caType: "enterprise_root", enterprise: true, serviceState: "running",
  certificate: { subject: "CN=Corp CA", thumbprint: "AB", notAfter: "2031-01-01T00:00:00Z", daysLeft: 1500, signatureAlgorithm: "sha256RSA", keyLength: 4096 },
  crl: null, counts: { pending: 0, issued: 3, revoked: 0, failed: 0 },
};
const SHA = "ab12cd34ef567890ab12cd34ef567890ab12cd34ef567890ab12cd34ef567890";
const backup = (over: Partial<CaBackup> = {}): CaBackup => ({
  id: "b1", organizationId: SERVER.organizationId, siteId: SERVER.siteId, deviceId: "d1", deviceName: "CA1", caName: "Corp CA", caThumbprint: "AB", caType: "enterprise_root",
  hostName: "CA1", osBuild: "26100", includeKey: true, keyProvider: "RSA#Microsoft Software Key Storage Provider", crlNumber: 41, backupTime: "2026-12-01T02:00:00Z",
  status: "ready", reason: "", trigger: "scheduled", parts: [{ name: "ca.zip", kind: "database", size: 2048, sha256: SHA }, { name: "ca.p12", kind: "key", size: 1024, sha256: "ff".repeat(32) }],
  size: 3072, structureVerifiedAt: null, keyVerifiedAt: null, verifyNote: "", startedBy: "", createdAt: "2026-12-01T02:00:00Z", completedAt: "2026-12-01T02:01:00Z",
  deviceRemoved: false, hasPassword: true, ...over,
});
const POLICY: BackupPolicyView = {
  policy: { deviceId: "d1", caName: "Corp CA", enabled: true, schedule: { kind: "daily", at: "02:00" }, includeKey: true, keepCount: 14, localCopies: 1, nextRunAt: "2026-12-07T02:00:00Z", lastRunAt: null, updatedBy: "paul", updatedAt: "2026-12-01T00:00:00Z" },
  serverBytes: 6144, lastBackup: "2026-12-01T02:00:00Z", overdue: false,
};
const PREVIEW: RestorePreview = { backupId: "b1", knownRevocations: 2, refusals: [], open: false };
const admin = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "ca.view", "ca.manage"] });
const readiness = (canOpen: boolean) => ({
  state: canOpen ? "ready" : "sealed", orgCredentialKey: true, canSeal: true, canOpen,
});

function routes(opts: { canOpen?: boolean; policy?: BackupPolicyView; items?: CaBackup[] } = {}) {
  return {
    ...baseRoutes(admin),
    "GET /devices/:id": ok(SERVER),
    "GET /devices/:id/roles": ok(ROLES),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "POST /devices/:id/winmod-read/:action": (req: { params: Record<string, string> }) =>
      ok({ action: req.params.action, takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: req.params.action }),
    "GET /winmod/runs/:id": (req: { params: Record<string, string> }) =>
      ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: true, data: STATUS }),
    "GET /organizations/:id/keystore-readiness": ok(readiness(opts.canOpen ?? true)),
    "GET /devices/:id/ca-backups/policy": ok(opts.policy ?? POLICY),
    "GET /devices/:id/ca-backups": ok({ items: opts.items ?? [backup()] }),
    "GET /devices/:id/ca-restores": ok({ items: [] }),
    "GET /ca-backups/:id/restore-preview": ok(PREVIEW),
    "POST /ca-backups/:id/restore": ok({ id: "r1", status: "running" }),
    "PUT /devices/:id/ca-backups/policy": ok({}),
    "POST /devices/:id/ca-backups": ok(backup({ status: "running" })),
  } as Parameters<typeof installFakeApi>[0];
}

async function openBackups() {
  renderApp("/devices/d1?tab=roles");
  await userEvent.click(await screen.findByRole("radio", { name: "Backups" }));
}

describe("the CA's backups", () => {
  it("lists a backup with its size, contents, checksum and whether the keystore holds the password", async () => {
    installFakeApi(routes());
    await openBackups();
    const row = (await screen.findByText("database and key")).closest("tr")!;
    expect(within(row).getByText("3.0 KiB")).toBeInTheDocument();
    expect(within(row).getByText("ab12cd34ef567890…")).toBeInTheDocument();
    expect(within(row).getByText("Held")).toBeInTheDocument();
    expect(screen.getByText(/Restoring a backup onto a rebuilt server is not yet available/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /rebuilt/i })).toBeNull();
  });

  it("says when the keystore is sealed and offers no key check or password then", async () => {
    installFakeApi(routes({ canOpen: false }));
    await openBackups();
    expect(await screen.findByText(/New backups still work; restoring or showing a key needs the keystore open/)).toBeInTheDocument();
    const row = (await screen.findByText("database and key")).closest("tr")!;
    fireEvent.contextMenu(row);
    const menu = await screen.findByRole("menu");
    expect(within(menu).getByRole("menuitem", { name: /Verify the key/ })).toHaveAttribute("aria-disabled", "true");
    expect(within(menu).getByRole("menuitem", { name: /Show the password/ })).toHaveAttribute("aria-disabled", "true");
    expect(within(menu).getByRole("menuitem", { name: /Restore on this CA/ })).not.toHaveAttribute("aria-disabled", "true");
  });

  it("restores in place only with both names typed, and says what changes", async () => {
    const api = installFakeApi(routes());
    await openBackups();
    fireEvent.contextMenu((await screen.findByText("database and key")).closest("tr")!);
    await userEvent.click(await screen.findByRole("menuitem", { name: /Restore on this CA/ }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(/Revocations are re-applied, never undone/)).toBeInTheDocument();
    expect(within(dialog).getByText(/revocation list number never goes backwards/)).toBeInTheDocument();
    expect(await within(dialog).findByText(/EasyRMM itself revoked 2 certificates/)).toBeInTheDocument();
    const go = within(dialog).getByRole("button", { name: "Restore" });
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/computer's name/), "CA1");
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/CA's name/), "Corp CA");
    await userEvent.click(within(dialog).getByLabelText(/The CA's settings/));
    await userEvent.click(go);
    await waitFor(() => expect(api.callsTo("POST /ca-backups/:id/restore")).toHaveLength(1));
    expect(api.callsTo("POST /ca-backups/:id/restore")[0]!.body).toEqual({
      confirmComputer: "CA1", confirmCa: "Corp CA", options: { restoreConfig: true, restoreTemplates: false, ackOutside: false },
    });
  });

  it("refuses a restore the server already knows would fail", async () => {
    const r = routes();
    (r as Record<string, unknown>)["GET /ca-backups/:id/restore-preview"] = ok({ ...PREVIEW, refusals: ["restore_running"], open: true });
    installFakeApi(r);
    await openBackups();
    fireEvent.contextMenu((await screen.findByText("database and key")).closest("tr")!);
    await userEvent.click(await screen.findByRole("menuitem", { name: /Restore on this CA/ }));
    const dialog = await screen.findByRole("dialog");
    expect(await within(dialog).findByText(/restore of this computer is already running/)).toBeInTheDocument();
    await userEvent.type(within(dialog).getByLabelText(/computer's name/), "CA1");
    await userEvent.type(within(dialog).getByLabelText(/CA's name/), "Corp CA");
    expect(within(dialog).getByRole("button", { name: "Restore" })).toBeDisabled();
  });

  it("forces the key choice when turning backups on", async () => {
    const api = installFakeApi(routes({ policy: { policy: null, serverBytes: 0, lastBackup: null, overdue: false } }));
    await openBackups();
    await userEvent.click(await screen.findByRole("button", { name: "Turn on backups" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText(/The CA's name/), "Corp CA");
    await userEvent.type(within(dialog).getByLabelText(/Type the CA's name again/), "Corp CA");
    const save = within(dialog).getByRole("button", { name: "Save" });
    expect(save).toBeDisabled();
    await userEvent.selectOptions(within(dialog).getByLabelText(/private key/), "no");
    expect(save).toBeEnabled();
    await userEvent.click(save);
    await waitFor(() => expect(api.callsTo("PUT /devices/:id/ca-backups/policy")).toHaveLength(1));
    expect(api.callsTo("PUT /devices/:id/ca-backups/policy")[0]!.body).toMatchObject({ caName: "Corp CA", includeKey: false, schedule: { kind: "daily", at: "02:00" }, keepCount: 14, localCopies: 1, confirm: "Corp CA" });
  });

  it("starts a backup now", async () => {
    const api = installFakeApi(routes());
    await openBackups();
    await userEvent.click(await screen.findByRole("button", { name: "Back up now" }));
    await waitFor(() => expect(api.callsTo("POST /devices/:id/ca-backups")).toHaveLength(1));
  });
});
