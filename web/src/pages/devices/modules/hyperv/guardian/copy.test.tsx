import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import type { Permission } from "../../../../../api/types";
import { opActions, type HvOperation } from "../tasks/operations";
import type { VmDetail } from "../types";
import { CopyDialog } from "./CopyDialog";
import { GuardiansCard } from "./GuardiansCard";
import { SecurityCard } from "./SecurityCard";
import type { Guardian, HostGuardians, TpmStatus } from "./types";

// W3-6b: the guardian copy, the console's part (ADR-0115 section 8.5). Three requests, each confirmed with this host's name; the console never
// sees the envelope or a key, and a copy that fails half way is canceled on the receiving host.

const HOST = device("d1", "HV1", { platform: "windows" });
const PEER = device("d2", "HV2", { platform: "windows" });
const TRUST: Permission[] = ["hyperv.view", "hyperv.manage", "hyperv.trust"];
const OWN: Guardian = { name: "UntrustedGuardian", signingThumbprint: "00d52ee525953a6bfc28830bf9cc8db789c13f51", encryptionThumbprint: "997ECCD7DB61A935978B5797BA84C38EFF8F775A", signingKeyHere: true, encryptionKeyHere: true, notAfter: null };
const B: Guardian = { name: "UntrustedGuardian", signingThumbprint: "8A185E97DFCE9745935203776332944E5F69776A", encryptionThumbprint: "FE4D171E286E4A6503F9F06BD7B015A5607D91C1", signingKeyHere: true, encryptionKeyHere: true, notAfter: null };
const COPY: Guardian = { ...B, name: "EasyRMM HV3 1d436607", signingThumbprint: "A448D466B5FAC6D03885D27EADFE0E8908F69127", encryptionThumbprint: "DF997B99A006D0429BCCEEBFA9219CD64780EA55" };
const hgs = { mode: "local", guarded: false, attestation: "passed", keyProtectionServerUrl: "", attestationServerUrl: "" };
const ON_HV1: HostGuardians = {
  available: true,
  truncated: false,
  hgs,
  guardians: [
    { ...OWN, local: true, exportable: true, importedByEasyRMM: false },
    { ...COPY, local: true, exportable: false, importedByEasyRMM: true },
  ],
};
const ON_HV2: HostGuardians = { available: true, truncated: false, hgs, guardians: [{ ...B, local: true, exportable: true, importedByEasyRMM: false }] };

const tpm = (extra: Partial<TpmStatus> = {}): TpmStatus => ({
  vmId: "g1", vmName: "web-1", generation: 2, state: "running", tpm: true, encryptState: false, shielded: false, needsProtector: true, clientAvailable: true,
  protector: { readable: true, length: 5183, sha256: "ab", owner: OWN, guardians: [] }, hostCanOpen: true, ownerHere: true, ...extra,
});
const vm = (extra: Partial<VmDetail> = {}): VmDetail => ({ id: "g1", name: "web-1", state: "running", generation: 2, clustered: false, shielded: false, security: { tpm: true, shielded: false }, ...extra }) as VmDetail;

/** The receive's record on HV2 while it waits at its await step. */
const waiting = (id: string): Partial<HvOperation> => ({
  id, deviceId: "d2", deviceName: "HV2", kind: "guardian_receive", action: "hyperv.guardian_receive", state: "running", open: true, epoch: 1,
  steps: [
    { index: 0, name: "key", title: "", state: "done", percent: 100, jobId: null },
    { index: 1, name: "await", title: "", state: "running", percent: 0, jobId: null },
    { index: 2, name: "forget_key", title: "", state: "pending", percent: 0, jobId: null },
  ],
});

/** A fake server: each request is kept; refuse names the action the host refuses. */
function install(refuse?: string) {
  const runs: FakeRequest[] = [];
  let opId = "";
  const done = (action: string, data: unknown) => ok({ runId: action, deviceId: "d1", action, version: 1, status: "succeeded", finishedAt: "2026-12-26T10:00:00Z", ok: true, data });
  installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: TRUST })),
    "GET /devices": ok({ items: [HOST, PEER] }),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) => {
      const action = req.params.action!;
      const data = action === "hyperv.vm_tpm_status" ? tpm() : action === "hyperv.op_status" ? { entries: [], tombstones: [], truncated: false } : req.params.id === "d1" ? ON_HV1 : ON_HV2;
      return ok({ action, takenAt: "2026-12-26T10:00:00Z", stale: false, data, refreshing: false, offline: false });
    },
    "GET /devices/:id/hyperv/operations": () => ok({ items: opId ? [waiting(opId)] : [] }),
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs.push(req);
      const action = req.params.action!;
      if (action === "hyperv.guardian_receive") opId = (req.body as { params: { opId: string } }).params.opId;
      return ok({ jobId: "j", runId: action, action, status: "queued", expiresAt: "2026-12-26T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) => {
      const action = req.params.id!;
      if (action === refuse) return ok({ runId: action, deviceId: "d1", action, version: 1, status: "succeeded", finishedAt: "2026-12-26T10:00:00Z", ok: false, failure: { code: "guardian_not_exportable", message: "x" } });
      if (action === "hyperv.guardian_receive") return done(action, { opId, jobId: null, state: "running", revision: 4, epoch: 1, alreadyStarted: false });
      return done(action, { opId, epoch: 1, state: "running" });
    },
  } as Parameters<typeof installFakeApi>[0]);
  return { runs, opId: () => opId };
}

const sent = (r: FakeRequest) => ({ device: r.params.id, action: r.params.action, ...(r.body as { params: Record<string, unknown>; confirm?: string }) });

async function copyTo(name = "HV1") {
  await screen.findByRole("option", { name: "HV2" });
  await userEvent.selectOptions(screen.getByLabelText("The other host"), "d2");
  await userEvent.type(screen.getByRole("textbox", { name: /HV1/ }), name);
  await userEvent.click(screen.getByRole("button", { name: "Copy the guardian" }));
}

describe("the guardian copy", () => {
  it("receives, sends and imports, each confirmed with this host's name, and never carries a key", async () => {
    const { runs, opId } = install();
    renderWithProviders(<CopyDialog device={HOST} guardian={OWN} onClose={() => undefined} pollMs={1} />);
    await copyTo();
    await waitFor(() => expect(runs).toHaveLength(3));
    const [recv, send, imp] = runs.map(sent);
    const thumbs = { signingThumbprint: OWN.signingThumbprint.toUpperCase(), encryptionThumbprint: OWN.encryptionThumbprint };
    expect(recv).toMatchObject({ device: "d2", action: "hyperv.guardian_receive", confirm: "hyperv.guardian_receive:HV1", params: { opId: opId(), peerDeviceId: "d1", sourceName: "HV1", ...thumbs } });
    expect(Object.keys(recv!.params).sort()).toEqual(["encryptionThumbprint", "opId", "pairOpId", "peerDeviceId", "signingThumbprint", "sourceName"]);
    expect(send).toMatchObject({ device: "d1", action: "hyperv.guardian_send", confirm: "hyperv.guardian_send:HV1", params: { device: "HV1", pairOpId: opId(), peerDeviceId: "d2", ...thumbs } });
    expect(imp).toMatchObject({ device: "d2", action: "hyperv.guardian_import", confirm: "hyperv.guardian_import:HV1", params: { opId: opId(), epoch: 1, sourceName: "HV1" } });
    expect(JSON.stringify(runs)).not.toMatch(/envelope|receiveKey|modulus/i);
  });

  it("cancels the receive when a later step is refused, and says nothing was added", async () => {
    const { runs, opId } = install("hyperv.guardian_send");
    renderWithProviders(<CopyDialog device={HOST} guardian={OWN} onClose={() => undefined} pollMs={1} />);
    await copyTo();
    expect(await screen.findByText(/The copy was canceled: HV2 deleted its one-time key, and nothing was added/)).toBeInTheDocument();
    const end = runs.map(sent).find((r) => r.action === "hyperv.op_pair_end");
    expect(end).toMatchObject({ device: "d2", params: { opId: opId(), epoch: 1 } });
    expect(runs.map(sent).some((r) => r.action === "hyperv.guardian_import")).toBe(false);
  });

  it("is not offered to a host that holds the guardian already", async () => {
    install();
    renderWithProviders(<CopyDialog device={HOST} guardian={B} onClose={() => undefined} />);
    await screen.findByRole("option", { name: "HV2" });
    await userEvent.selectOptions(screen.getByLabelText("The other host"), "d2");
    expect(await screen.findByText(/HV2 has this guardian already/)).toBeInTheDocument();
    await userEvent.type(screen.getByRole("textbox", { name: /HV1/ }), "HV1");
    expect(screen.getByRole("button", { name: "Copy the guardian" })).toBeDisabled();
  });
});

describe("the Guardians card", () => {
  it("copies this host's own guardian, and removes only one EasyRMM added, confirmed with the host's name", async () => {
    const { runs } = install();
    renderWithProviders(<GuardiansCard device={HOST} offline={false} />);
    expect(await screen.findByText(/This host's own guardian/)).toBeInTheDocument();
    expect(screen.getByText(/A copy of the guardian of HV3/)).toBeInTheDocument();
    expect(screen.getAllByRole("button", { name: "Copy to another host..." })).toHaveLength(1);
    await userEvent.click(screen.getByRole("button", { name: "Remove the guardian EasyRMM HV3 1d436607" }));
    const dialog = screen.getByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox", { name: /HV1/ }), "HV1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Remove" }));
    await waitFor(() => expect(runs).toHaveLength(1));
    expect(sent(runs[0]!)).toMatchObject({
      device: "d1",
      action: "hyperv.guardian_remove",
      confirm: "hyperv.guardian_remove:HV1",
      params: { device: "HV1", signingThumbprint: COPY.signingThumbprint, encryptionThumbprint: COPY.encryptionThumbprint },
    });
  });

  it("offers no copy of a guardian whose keys cannot be exported", async () => {
    install();
    const own = ON_HV1.guardians[0]!;
    installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: TRUST })),
      "POST /devices/:id/winmod-read/:action": ok({ action: "hyperv.host_guardians", takenAt: "2026-12-26T10:00:00Z", stale: false, data: { ...ON_HV1, guardians: [{ ...own, exportable: false }] }, refreshing: false, offline: false }),
    } as Parameters<typeof installFakeApi>[0]);
    renderWithProviders(<GuardiansCard device={HOST} offline={false} />);
    expect(await screen.findByRole("button", { name: "Copy to another host..." })).toBeDisabled();
  });
});

describe("the copy as the grant's fallback", () => {
  it("is offered for a clustered VM, where the grant is not", async () => {
    install();
    renderWithProviders(<SecurityCard device={HOST} vm={vm({ clustered: true })} />);
    expect(await screen.findByRole("button", { name: "Copy this host's guardian..." })).toBeEnabled();
    expect(screen.getByRole("button", { name: "Let another host open it" })).toBeDisabled();
    expect(screen.getByText(/copy this host's guardian to the other nodes/)).toBeInTheDocument();
  });

  it("is offered by the grant for a VM that cannot be turned off", async () => {
    install();
    renderWithProviders(<SecurityCard device={HOST} vm={vm()} />);
    await userEvent.click(await screen.findByRole("button", { name: "Let another host open it" }));
    expect(screen.getByText(/If it cannot be turned off, copy this host's guardian/)).toBeInTheDocument();
    await userEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Copy this host's guardian..." }));
    expect(await screen.findByText("Copy this host's guardian to another host")).toBeInTheDocument();
  });

  it("can be canceled in Tasks while the receive waits", () => {
    const op = { ...waiting("o1"), hold: true, peerDeviceIds: ["d1"], winmodJobIds: [] } as unknown as HvOperation;
    expect(opActions(op, () => true).map((a) => a.key)).toContain("endcopy");
    expect(opActions({ ...op, kind: "vm_receive" }, () => true).map((a) => a.key)).not.toContain("endcopy");
    expect(opActions(op, (p) => p === "hyperv.view").map((a) => a.key)).not.toContain("endcopy");
  });
});
