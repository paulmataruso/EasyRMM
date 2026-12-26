import { beforeEach, describe, expect, it, vi } from "vitest";
import { screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeReply } from "../../../../../test/fakeApi";
import { renderWithProviders } from "../../../../../test/render";
import * as copy from "../../../../../components/Copy";
import type { DirectoryStatus } from "../types";
import { ReportsSection } from "./ReportsSection";
import { toCsv } from "./reports";
import type { Lockouts, Report, ReportRow } from "./types";

const HELPDESK = sessionView({ isSuperAdmin: false, permissions: ["ad.view", "ad.helpdesk"] });
const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["ad.view", "ad.helpdesk", "ad.manage"] });
const STATUS = {
  domain: "corp.test", controller: "dc2.corp.test", pdcEmulator: "dc1.corp.test", readOnly: false, recycleBinEnabled: false,
  passwordPolicy: { minLength: 7 },
} as DirectoryStatus;

const row = (over: Partial<ReportRow>): ReportRow => ({
  id: "S-1-5-21-1-2-3-1104", sam: "ann", name: "Ann Ordinary", kind: "user", upn: "", enabled: true, lockedOut: false, passwordExpired: false,
  controller: false, createdAt: "2026-01-01T00:00:00Z", lastLogonAt: null, passwordLastSetAt: null, accountExpiresAt: null,
  protection: "none", reason: "", ...over,
});

const PAGES: Record<string, Report> = {
  stale_users: { report: "stale_users", controller: "dc2.corp.test", days: 90, next: "ann", items: [row({})] },
  stale_computers: {
    report: "stale_computers", controller: "dc2.corp.test", days: 90, next: null,
    items: [row({ sam: "PC1$", name: "PC1", kind: "computer" }), row({ id: "d", sam: "DC1$", name: "DC1", kind: "computer", controller: true })],
  },
  empty_groups: { report: "empty_groups", controller: "dc2.corp.test", days: 90, next: null, items: [row({ sam: "Old", name: "Old Group", kind: "group" })] },
};
const LOCKS: Lockouts = {
  controller: "dc2.corp.test", pdcEmulator: "dc1.corp.test", isPdc: false, days: 7, truncated: true, logStartsAt: null,
  items: [
    { at: "2026-12-25T10:00:00Z", sam: "ann", caller: "PC7", account: row({ lockedOut: true }) },
    { at: "2026-12-25T09:00:00Z", sam: "PC1$", caller: "", account: null },
  ],
};

function fake(session = HELPDESK) {
  const asked: { action: string; params: Record<string, unknown> }[] = [];
  let last = "";
  let data: unknown;
  const answer = (action: string, params: Record<string, unknown>) => {
    asked.push({ action, params });
    last = action;
    data = action === "lockout_events" ? LOCKS : action === "account_report" ? PAGES[String(params.report)] : { done: true };
  };
  const api = installFakeApi({
    ...baseRoutes(session),
    "POST /devices/:id/winmod-read/:action": (req): FakeReply => {
      const action = req.params.action!.replace("active_directory.", "");
      answer(action, (req.body as { params: Record<string, unknown> }).params);
      return ok({ action, takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: "r" });
    },
    "POST /devices/:id/winmod/:action": (req): FakeReply => {
      answer(req.params.action!.replace("active_directory.", ""), (req.body as { params: Record<string, unknown> }).params);
      return ok({ jobId: "j", runId: "r", action: last, status: "queued", expiresAt: "2026-12-26T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (): FakeReply => ok({ runId: "r", deviceId: "d1", action: last, version: 1, status: "succeeded", finishedAt: "2026-12-26T10:00:00Z", ok: true, data }),
  } as Parameters<typeof installFakeApi>[0]);
  return { api, asked };
}

describe("the directory reports", () => {
  beforeEach(() => vi.restoreAllMocks());

  it("reads the chosen report by itself, says when it was cut, and exports the rows", async () => {
    const save = vi.spyOn(copy, "downloadText").mockImplementation(() => undefined);
    const { asked } = fake();
    renderWithProviders(<ReportsSection deviceId="d1" status={STATUS} />);
    expect(await screen.findByText("Ann Ordinary")).toBeInTheDocument();
    expect(asked[0]).toEqual({ action: "account_report", params: { report: "stale_users", pageSize: 100, days: 90 } });
    expect(screen.getByText(/there are more. The export holds only the rows shown/)).toBeInTheDocument();
    expect(screen.getByText(/up to 14 days behind/)).toBeInTheDocument();
    for (const name of ["Reset password", "Disable"]) expect(screen.getByRole("button", { name })).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Export CSV" }));
    expect(save).toHaveBeenCalledWith("stale_users-corp.test.csv", expect.stringContaining('"Ann Ordinary","ann","user","Enabled"'));
    await userEvent.click(screen.getByRole("button", { name: "Show more" }));
    await vi.waitFor(() => expect(asked.at(-1)!.params.after).toBe("ann"));
  });

  it("offers a computer's and a group's changes only to who may manage, and never on a controller", async () => {
    fake(ADMIN);
    renderWithProviders(<ReportsSection deviceId="d1" status={STATUS} />);
    await userEvent.selectOptions(await screen.findByLabelText("Report"), "stale_computers");
    expect(await screen.findByText("PC1")).toBeInTheDocument();
    expect(screen.getAllByRole("button", { name: "Disable" })).toHaveLength(1);
    await userEvent.selectOptions(screen.getByLabelText("Report"), "empty_groups");
    expect(await screen.findByText("Old Group")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Add member" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Delete" })).toBeInTheDocument();
  });

  it("says which controller the lockouts were read from and offers to unlock", async () => {
    fake();
    renderWithProviders(<ReportsSection deviceId="d1" status={STATUS} />);
    await userEvent.selectOptions(await screen.findByLabelText("Report"), "lockouts");
    expect(await screen.findByText("PC7")).toBeInTheDocument();
    expect(screen.getByText("This is not the PDC emulator")).toBeInTheDocument();
    expect(screen.getByText(/The newest 2 are shown; there are more/)).toBeInTheDocument();
    expect(screen.getByText("Not recorded")).toBeInTheDocument();
    expect(screen.getAllByRole("button", { name: "Unlock" })).toHaveLength(1);
  });

  it("writes a formula as text in CSV", () => {
    expect(toCsv(["a"], [['=1+1 "x"']])).toBe('\ufeff"a"\r\n"\'=1+1 ""x"""\r\n');
  });
});
