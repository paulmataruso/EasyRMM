import { describe, expect, it } from "vitest";
import { screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { Permission } from "../../../../../api/types";
import { SETTINGS_CARDS } from "../settings/cards";
import type { VmDetail } from "../types";
import { canOpen, grantedHost, shortThumb } from "./tpm";
import { SecurityCard } from "./SecurityCard";
import type { Guardian, HostGuardians, PublicGuardian, TpmStatus } from "./types";

// W3-6a: which hosts can open a VM's TPM, and the per-VM grant (ADR-0115 sections 8 and 10).

const HOST = device("d1", "HV1", { platform: "windows" });
const PEER = device("d2", "HV2", { platform: "windows" });
const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const OWNER: Guardian = { name: "UntrustedGuardian", signingThumbprint: "00D52EE525953A6BFC28830BF9CC8DB789C13F51", encryptionThumbprint: "997ECCD7DB61A935978B5797BA84C38EFF8F775A", signingKeyHere: true, encryptionKeyHere: true, notAfter: null };
const B: Guardian = { name: "UntrustedGuardian", signingThumbprint: "8A185E97DFCE9745935203776332944E5F69776A", encryptionThumbprint: "FE4D171E286E4A6503F9F06BD7B015A5607D91C1", signingKeyHere: false, encryptionKeyHere: false, notAfter: null };

const status = (extra: Partial<TpmStatus> = {}, guardians: Guardian[] = []): TpmStatus => ({
  vmId: G1, vmName: "web-1", generation: 2, state: "off", tpm: true, encryptState: false, shielded: false, needsProtector: true, clientAvailable: true,
  protector: { readable: true, length: 5183, sha256: "ab", owner: OWNER, guardians }, hostCanOpen: true, ownerHere: true, ...extra,
});
const hostGuardians = (gs: { g: Guardian; name: string; here: boolean }[]): HostGuardians => ({
  available: true, truncated: false, hgs: { mode: "local", guarded: false, attestation: "passed", keyProtectionServerUrl: "", attestationServerUrl: "" },
  guardians: gs.map(({ g, name, here }) => ({ ...g, name, signingKeyHere: here, encryptionKeyHere: here, local: here, exportable: here ? true : null, importedByEasyRMM: name.startsWith("EasyRMM ") })),
});
const ON_HV1 = hostGuardians([{ g: OWNER, name: "UntrustedGuardian", here: true }, { g: B, name: "EasyRMM HV2 c47c857b", here: false }]);
const ON_HV2 = hostGuardians([{ g: B, name: "UntrustedGuardian", here: true }]);
const EXPORT: PublicGuardian = { name: "UntrustedGuardian", signingThumbprint: B.signingThumbprint, encryptionThumbprint: B.encryptionThumbprint, notAfter: null, length: 5914, sha256: "2d" };

const vm = (extra: Partial<VmDetail> = {}): VmDetail => ({ id: G1, name: "web-1", state: "off", generation: 2, clustered: false, shielded: false, security: { tpm: true, shielded: false }, ...extra }) as VmDetail;

function install(permissions: Permission[], tpm: TpmStatus, refuse?: { code: string; message: string }) {
  const runs: FakeRequest[] = [];
  const reads: string[] = [];
  installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions })),
    "GET /devices": ok({ items: [HOST, PEER] }),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) => {
      const action = req.params.action!;
      reads.push(`${req.params.id} ${action}`);
      const data = action === "hyperv.vm_tpm_status" ? tpm : action === "hyperv.guardian_export_public" ? EXPORT : req.params.id === "d1" ? ON_HV1 : ON_HV2;
      return ok({ action, takenAt: "2026-12-26T10:00:00Z", stale: false, data, refreshing: false, offline: false });
    },
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs.push(req);
      return ok({ jobId: "j", runId: "r1", action: req.params.action, status: "queued", expiresAt: "2026-12-26T11:00:00Z" });
    },
    "GET /winmod/runs/:id": () =>
      refuse
        ? ok({ runId: "r1", deviceId: "d1", action: "hyperv.vm_tpm_grant_host", version: 1, status: "succeeded", finishedAt: "2026-12-26T10:00:00Z", ok: false, failure: refuse })
        : ok({ runId: "r1", deviceId: "d1", action: "hyperv.vm_tpm_grant_host", version: 1, status: "succeeded", finishedAt: "2026-12-26T10:00:00Z", ok: true,
          data: { opId: "o", jobId: "j2", state: "running", revision: 1, epoch: 1, alreadyStarted: false } }),
  } as Parameters<typeof installFakeApi>[0]);
  return { runs, reads };
}

const TRUST: Permission[] = ["hyperv.view", "hyperv.manage", "hyperv.trust"];

describe("the TPM rules the console shows", () => {
  it("says a host can open a TPM when it holds the encryption key of the owner or of a guardian of the protector", () => {
    expect(canOpen(status(), ON_HV1)).toBe(true);
    expect(canOpen(status(), ON_HV2)).toBe(false);
    expect(canOpen(status({}, [B]), ON_HV2)).toBe(true);
    // the public part alone (an imported guardian) is not the key
    expect(canOpen(status({}, [B]), hostGuardians([{ g: B, name: "EasyRMM HV2 c47c857b", here: false }]))).toBe(false);
    expect(canOpen(status({ needsProtector: false }), ON_HV2)).toBe(true);
    expect(canOpen(status({ protector: { readable: false, length: 0, sha256: "", owner: null, guardians: [] } }), ON_HV2)).toBeNull();
    expect(canOpen(status(), { ...ON_HV2, truncated: true })).toBeNull();
    expect(canOpen(status(), { ...ON_HV2, available: false })).toBe(false);
  });

  it("knows the host of a guardian a grant added, and no other", () => {
    expect(grantedHost("EasyRMM HV2 c47c857b")).toBe("HV2");
    expect(grantedHost("UntrustedGuardian")).toBeNull();
    expect(grantedHost("EasyRMM HV2 c47c857")).toBeNull();
    expect(shortThumb(B.signingThumbprint)).toBe("8A18…776A");
  });

  it("is a card of the Settings view", () => {
    expect(SETTINGS_CARDS.find((c) => c.id === "security")?.permission).toBe("hyperv.view");
  });
});

describe("the Security card", () => {
  it("says only this host can open a TPM nobody was granted", async () => {
    install(TRUST, status());
    renderWithProviders(<SecurityCard device={HOST} vm={vm()} />);
    expect(await screen.findByText(/Only this host can open this TPM/)).toBeInTheDocument();
    expect(screen.getByText("This host")).toBeInTheDocument();
  });

  it("names the host a grant added, from the guardian's name on this host", async () => {
    install(TRUST, status({}, [B]));
    renderWithProviders(<SecurityCard device={HOST} vm={vm()} />);
    expect(await screen.findByText("HV2")).toBeInTheDocument();
    expect(screen.queryByText(/Only this host/)).not.toBeInTheDocument();
  });

  it("says a TPM that is off needs nothing, and offers no grant", async () => {
    install(TRUST, status({ tpm: false, needsProtector: false, protector: { readable: false, length: 0, sha256: "", owner: null, guardians: [] }, hostCanOpen: null, ownerHere: null }));
    renderWithProviders(<SecurityCard device={HOST} vm={vm()} />);
    expect(await screen.findByText(/needs no key to start/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Let another host open it" })).not.toBeInTheDocument();
  });

  it.each([
    ["without hyperv.trust", ["hyperv.view", "hyperv.manage"] as Permission[], vm(), /right to manage trust/],
    ["on a clustered VM", TRUST, vm({ clustered: true }), /clustered/],
    ["on a shielded VM", TRUST, vm({ shielded: true }), /shielded/],
  ])("offers no grant %s", async (_n, permissions, v, why) => {
    install(permissions, status());
    renderWithProviders(<SecurityCard device={HOST} vm={v} />);
    expect(await screen.findByRole("button", { name: "Let another host open it" })).toBeDisabled();
    expect(screen.getByText(why)).toBeInTheDocument();
  });

  it("is not shown for a Generation 1 VM", () => {
    install(TRUST, status());
    renderWithProviders(<SecurityCard device={HOST} vm={vm({ generation: 1 })} />);
    expect(screen.queryByText("Security")).not.toBeInTheDocument();
  });
});

describe("the grant dialog", () => {
  it("reads the other host's guardian, asks for the name, and sends the host, the start choice and an operation ID only", async () => {
    const { runs, reads } = install(TRUST, status());
    renderWithProviders(<SecurityCard device={HOST} vm={vm()} />);
    await userEvent.click(await screen.findByRole("button", { name: "Let another host open it" }));
    await userEvent.selectOptions(screen.getByLabelText("The other host"), "d2");
    expect(await screen.findByText(/signing certificate 8A18…776A/)).toBeInTheDocument();
    expect(reads).toContain("d2 hyperv.guardian_export_public");
    expect(reads).toContain("d2 hyperv.host_guardians");
    await userEvent.type(screen.getByRole("textbox", { name: /web-1/ }), "web-1");
    await userEvent.click(screen.getByRole("button", { name: "Let it open the TPM" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    const body = runs[0]!.body as { params: Record<string, unknown> };
    expect(runs[0]!.params.action).toBe("hyperv.vm_tpm_grant_host");
    expect(Object.keys(body.params).sort()).toEqual(["opId", "peerDeviceId", "startVm", "vmId", "vmName"]);
    expect(body.params.peerDeviceId).toBe("d2");
    expect(body.params.startVm).toBe(true);
  });

  it("says a running VM must be turned off, and cannot be confirmed", async () => {
    install(TRUST, status({ state: "running" }));
    renderWithProviders(<SecurityCard device={HOST} vm={vm({ state: "running" })} />);
    await userEvent.click(await screen.findByRole("button", { name: "Let another host open it" }));
    await userEvent.selectOptions(screen.getByLabelText("The other host"), "d2");
    expect(screen.getByText(/Turn the virtual machine off first/)).toBeInTheDocument();
    await userEvent.type(screen.getByRole("textbox", { name: /web-1/ }), "web-1");
    expect(screen.getByRole("button", { name: "Let it open the TPM" })).toBeDisabled();
  });

  it("says when the other host can already open it", async () => {
    install(TRUST, status({}, [B]));
    renderWithProviders(<SecurityCard device={HOST} vm={vm()} />);
    await userEvent.click(await screen.findByRole("button", { name: "Let another host open it" }));
    await userEvent.selectOptions(screen.getByLabelText("The other host"), "d2");
    expect(await screen.findByText(/can already open this virtual machine's TPM/)).toBeInTheDocument();
  });

  it("shows a refusal in words", async () => {
    install(TRUST, status(), { code: "guardian_mismatch", message: "x" });
    renderWithProviders(<SecurityCard device={HOST} vm={vm()} />);
    await userEvent.click(await screen.findByRole("button", { name: "Let another host open it" }));
    await userEvent.selectOptions(screen.getByLabelText("The other host"), "d2");
    await screen.findByText(/signing certificate/);
    await userEvent.type(screen.getByRole("textbox", { name: /web-1/ }), "web-1");
    await userEvent.click(screen.getByRole("button", { name: "Let it open the TPM" }));
    expect(await screen.findByText(/guardian/i, { selector: "[role=alert] *, [role=alert]" })).toBeInTheDocument();
  });
});
