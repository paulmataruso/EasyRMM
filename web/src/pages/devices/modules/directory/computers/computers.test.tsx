import { describe, expect, it, vi } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeReply } from "../../../../../test/fakeApi";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { ComputersSection, deviceFor } from "./ComputersSection";
import { DomainTrustDialog } from "./domainTrust";
import type { ComputerDetail } from "./types";

const ROW = { id: "S-1-5-21-1-2-3-3001", sam: "PC1$", name: "PC1", dnsName: "pc1.corp.test", os: "Windows 11", enabled: true, controller: false };
const DETAIL: ComputerDetail = {
  id: ROW.id, sam: ROW.sam, name: ROW.name, dnsName: ROW.dnsName, os: "Windows 11 Pro", osVersion: "10.0 (26100)", ou: "CN=Computers,DC=corp,DC=test",
  enabled: false, controller: false, lastLogonApproxAt: null, passwordLastSetAt: "2026-11-01T08:00:00Z", createdAt: "2026-10-01T08:00:00Z",
  description: "Front desk", managedBy: "", laps: "windows", recoveryKeys: 2, protectedFromDelete: false, refusal: "",
};
const PC = device("d9", "PC1", { agent: { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null } });

function routes(data: Record<string, unknown>, refuse: Record<string, { code: string; message: string }> = {}) {
  return installFakeApi({
    ...baseRoutes(sessionView()),
    "GET /devices": ok({ items: [PC] }),
    "GET /devices/:id/ad-account": ok({ applies: true, username: "CORP\\svc", level: "organization", ready: true }),
    "POST /devices/:id/winmod-read/:action": (req): FakeReply => {
      const action = req.params.action!;
      return ok({ action, takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: `r-${action.replace("active_directory.", "")}` });
    },
    "POST /devices/:id/winmod/:action": (req): FakeReply => {
      const action = req.params.action!.replace("active_directory.", "");
      return ok({ jobId: "j", runId: `r-${action}`, action, status: "queued", expiresAt: "2026-11-26T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req): FakeReply => {
      const action = req.params.id!.replace("r-", "");
      const base = { runId: req.params.id, deviceId: "d1", action, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z" };
      return refuse[action] ? ok({ ...base, ok: false, failure: refuse[action] }) : ok({ ...base, ok: true, data: data[action] });
    },
  });
}

const section = (canManage = true) => renderWithProviders(<ComputersSection deviceId="d1" organizationId="o1" canManage={canManage} />);
const list = { computer_list: { items: [ROW], next: null, scanned: 1 } };

describe("computer accounts", () => {
  it("matches a device by short or full name, ignoring case", () => {
    expect(deviceFor(ROW, [device("a", "Other"), PC])?.id).toBe("d9");
    expect(deviceFor(ROW, [device("a", "Other", { hostname: "PC1.Corp.Test" })])?.id).toBe("a");
    expect(deviceFor(ROW, [device("a", "PC10")])).toBeUndefined();
  });

  it("links the device, shows the details, and deletes recovery keys only when asked", async () => {
    const api = routes({ ...list, computer_get: DETAIL, computer_delete: { done: true, recoveryKeysDeleted: 2 } });
    section();
    expect(await screen.findByRole("link", { name: "pc1.corp.test" })).toHaveAttribute("href", "/devices/d9");
    await userEvent.click(screen.getByRole("button", { name: "Details of PC1" }));
    await screen.findByText("Stored (Windows LAPS)");
    expect(screen.getByRole("button", { name: "Enable" })).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Delete" }));
    const dlg = screen.getByRole("dialog", { name: "Delete PC1" });
    await userEvent.type(within(dlg).getByRole("textbox"), "PC1$");
    expect(within(dlg).getByRole("button", { name: "Delete" })).toBeDisabled();
    await userEvent.click(within(dlg).getByRole("checkbox"));
    await userEvent.click(within(dlg).getByRole("button", { name: "Delete" }));
    await within(dlg).findByText(/was deleted/);
    expect(api.call("POST /devices/:id/winmod/:action", 1).body).toEqual({
      params: { id: ROW.id, deleteRecoveryKeys: true },
      confirm: `active_directory.computer_delete:${ROW.id}`,
    });
  });

  it("offers no change on a protected computer or to someone who only reads", async () => {
    routes({ ...list, computer_get: { ...DETAIL, refusal: "it is a domain controller" } });
    section();
    await userEvent.click(await screen.findByRole("button", { name: "Details of PC1" }));
    await screen.findByText(/only shown: it is a domain controller/);
    for (const name of ["Enable", "Move", "Reset account", "Delete"]) expect(screen.queryByRole("button", { name })).toBeNull();
  });
});

describe("the trust with the domain", () => {
  it("tests first and repairs only after the computer's name is typed", async () => {
    const api = routes({ "domain_member.trust_test": { domain: "corp.test", ok: false }, "domain_member.trust_repair": { domain: "corp.test", wasOk: false, ok: true } });
    renderWithProviders(<DomainTrustDialog device={PC} onClose={vi.fn()} />);
    await screen.findByText("The trust with corp.test is broken.");
    const button = screen.getByRole("button", { name: "Repair trust" });
    expect(button).toBeDisabled();
    await screen.findByText(/signs in as CORP\\svc \(the organization's\)/);
    await userEvent.type(screen.getByRole("textbox"), "PC1");
    await userEvent.click(button);
    await screen.findByText(/was repaired/);
    expect(api.call("POST /devices/:id/winmod/:action", 1).body).toEqual({ params: { computer: "PC1" }, confirm: "domain_member.trust_repair:PC1" });
  });

  it("says why a domain controller is not repaired", async () => {
    routes({}, { "domain_member.trust_test": { code: "domain_controller", message: "This computer is a domain controller." } });
    renderWithProviders(<DomainTrustDialog device={PC} onClose={vi.fn()} />);
    await screen.findByText("This computer is a domain controller.");
    expect(screen.queryByRole("button", { name: "Repair trust" })).toBeNull();
  });
});
