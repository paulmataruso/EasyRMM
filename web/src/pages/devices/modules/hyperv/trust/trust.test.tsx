import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { Permission } from "../../../../../api/types";
import type { HvStatus } from "../types";
import { MigrationCard } from "./MigrationCard";
import type { TrustStatus } from "./types";

// The Host Migration card (ADR-0115 sections 2.3 to 2.5): who may change what, what each change sends, and what it shows.

const HOST = device("d2", "HV2", { platform: "windows" });
const PEER = device("d1", "HV1", { platform: "windows" });

const migration = { enabled: false, authentication: "cred_ssp", performance: "compression", maxMigrations: 2, maxStorageMigrations: 2, networks: [] as string[] };
const status = (m: Partial<typeof migration> = {}): HvStatus => ({
  serviceState: "running", tools: "present", toolsFeature: "installed", supported: true, osBuild: 26100, hypervisorPresent: true, serverCore: false,
  cluster: { node: false, name: "" },
  host: {
    logicalProcessors: 4, memoryBytes: 12e9, memoryFreeBytes: 9e9, vmPath: "C:\\VMs", vhdPath: "C:\\Disks", numaSpanning: true, enhancedSession: false,
    defaultVersion: "12.0", migration: { ...migration, ...m },
  },
  replicaServer: null, counts: { total: 0 }, volumes: [],
});

const trust = (extra: Partial<TrustStatus> = {}): TrustStatus => ({
  domainMember: true, domainController: false, domain: "contoso.test", computerName: "HV2", computerSid: "S-1-5-21-1-2-3-1002",
  members: [], grants: [], ended: [], smbInbound: false, listenerRule: true, smbEncryption: false, ...extra,
});
const GRANT = {
  grantId: "11111111-2222-3333-4444-555555555555", peerDeviceId: "d1", peerName: "HV1", peerSid: "S-1-5-21-1-2-3-1001", createdAt: "2026-12-26T10:00:00Z",
  expiresAt: "2026-12-26T14:00:00Z", added: true, deferred: false, overdue: false, armed: true, lastError: null,
};

const session = (...p: Permission[]) => sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "hyperv.view", ...p] });

function show(s: ReturnType<typeof sessionView>, opts: { migration?: Partial<typeof migration>; trust?: TrustStatus; failure?: { code: string; message: string } } = {}) {
  const api = installFakeApi({
    ...baseRoutes(s),
    "GET /devices": ok({ items: [HOST, PEER] }),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) =>
      ok({
        action: req.params.action, takenAt: "2026-12-26T10:00:00Z", stale: false, refreshing: false, offline: false,
        data: req.params.id === "d1" ? trust({ computerName: "HV1", computerSid: "S-1-5-21-1-2-3-1001" }) : (opts.trust ?? trust()),
      }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) =>
      ok({ jobId: "j", runId: "r1", action: req.params.action, status: "queued", expiresAt: "2026-12-26T11:00:00Z" }),
    "GET /winmod/runs/:id": () =>
      ok({
        runId: "r1", deviceId: "d2", action: "x", version: 1, status: "succeeded", finishedAt: "2026-12-26T10:00:00Z",
        ...(opts.failure ? { ok: false, failure: opts.failure } : { ok: true, data: { done: true } }),
      }),
  });
  renderWithProviders(<MigrationCard device={HOST} status={status(opts.migration)} offline={false} />);
  return api;
}

const sent = (api: ReturnType<typeof installFakeApi>) => api.callsTo("POST /devices/:id/winmod/:action").map((c) => ({ action: c.params.action, body: c.body as { params: Record<string, unknown>; confirm: string } }));

describe("the Migration card", () => {
  it("offers a viewer nothing to change", async () => {
    show(session());
    expect(await screen.findByText("No host is trusted by EasyRMM now.")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /migration/i })).toBeNull();
    expect(screen.queryByRole("button", { name: /Trust a host/ })).toBeNull();
  });

  it("keeps trust from someone who only manages Hyper-V", async () => {
    show(session("hyperv.manage"), { trust: trust({ grants: [GRANT] }) });
    expect(await screen.findByRole("button", { name: "Set up migration..." })).toBeEnabled();
    expect(await screen.findByText("HV1")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /Trust a host/ })).toBeNull();
    expect(screen.queryByRole("button", { name: /End the trust/ })).toBeNull();
    expect(screen.getByText("An organization administrator can trust a host.")).toBeInTheDocument();
  });

  it("sets migration up with what was chosen and the computer's name", async () => {
    const api = show(session("hyperv.manage"));
    await screen.findByText("No host is trusted by EasyRMM now.");
    await userEvent.click(await screen.findByRole("button", { name: "Set up migration..." }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.selectOptions(within(dialog).getByRole("combobox", { name: "Send memory with" }), "smb");
    await userEvent.click(within(dialog).getByRole("checkbox", { name: /Require SMB encryption/ }));
    await userEvent.type(within(dialog).getByRole("textbox", { name: /Only over this network/ }), "192.168.10.0/24");
    await userEvent.type(within(dialog).getByRole("textbox", { name: /to confirm/ }), "HV2");
    await userEvent.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(sent(api)).toHaveLength(1));
    expect(sent(api)[0]).toEqual({
      action: "hyperv.migration_configure",
      body: { params: { device: "HV2", enabled: true, performance: "smb", maxMigrations: 2, network: "192.168.10.0/24", requireSmbEncryption: true }, confirm: "hyperv.migration_configure:HV2" },
    });
  });

  it("warns when the traffic is not encrypted, and turns migration off", async () => {
    const api = show(session("hyperv.manage"), { migration: { enabled: true, authentication: "kerberos" } });
    expect(await screen.findByText("Live migration traffic is not encrypted")).toBeInTheDocument();
    await userEvent.click(await screen.findByRole("button", { name: "Turn off..." }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "HV2");
    await userEvent.click(within(dialog).getByRole("button", { name: "Turn off" }));
    await waitFor(() => expect(sent(api)[0]?.body.params).toEqual({ device: "HV2", enabled: false }));
  });

  it("trusts a host only after it was read, and shows the refusal of a wrong account", async () => {
    const api = show(session("hyperv.manage", "hyperv.trust"), { failure: { code: "trust_sid_mismatch", message: "no" } });
    await screen.findByText("No host is trusted by EasyRMM now.");
    await userEvent.click(await screen.findByRole("button", { name: "Trust a host..." }));
    const dialog = await screen.findByRole("dialog");
    const trustButton = within(dialog).getByRole("button", { name: "Trust" });
    expect(trustButton).toBeDisabled();
    await userEvent.selectOptions(within(dialog).getByRole("combobox", { name: "Host to trust" }), await within(dialog).findByRole("option", { name: "HV1" }));
    await within(dialog).findByText(/computer account is added to Hyper-V Administrators/);
    await userEvent.type(within(dialog).getByRole("textbox"), "HV2");
    await userEvent.click(trustButton);
    expect(await within(dialog).findByText(/Active Directory's account for the other computer is not the one/)).toBeInTheDocument();
    expect(sent(api)[0]?.action).toBe("hyperv.host_trust_grant");
    expect(sent(api)[0]?.body.params).toMatchObject({ device: "HV2", peerDeviceId: "d1", hours: 4 });
    expect(sent(api)[0]?.body.params.grantId).toMatch(/^[0-9a-f-]{36}$/);
    expect(sent(api)[0]?.body.confirm).toBe("hyperv.host_trust_grant:HV2");
  });

  it("shows a deferred trust, the members added by hand, and ends a trust", async () => {
    const api = show(session("hyperv.trust"), {
      trust: trust({ grants: [{ ...GRANT, deferred: true, overdue: true }], members: [{ sid: GRANT.peerSid, name: "CONTOSO\\HV1$" }, { sid: "S-1-5-21-9", name: "CONTOSO\\ops" }] }),
    });
    expect(await screen.findByText("Waiting for an operation to end")).toBeInTheDocument();
    expect(screen.getByText(/not added for a time by EasyRMM/)).toHaveTextContent("CONTOSO\\ops.");
    await userEvent.click(screen.getByRole("button", { name: "End the trust in HV1" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "HV2");
    await userEvent.click(within(dialog).getByRole("button", { name: "End trust" }));
    await waitFor(() => expect(sent(api)[0]?.body.params).toEqual({ device: "HV2", peerDeviceId: "d1", grantId: GRANT.grantId }));
    expect(sent(api)[0]?.body.confirm).toBe("hyperv.host_trust_revoke:HV2");
  });

  it("offers no trust on a computer outside a domain", async () => {
    show(session("hyperv.trust"), { trust: trust({ domainMember: false }) });
    expect(await screen.findByText(/not a member of an Active Directory domain/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Trust a host..." })).toBeDisabled();
  });
});
