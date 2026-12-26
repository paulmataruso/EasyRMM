import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeReply } from "../../../../../test/fakeApi";
import { renderWithProviders } from "../../../../../test/render";
import { TrustsSection, type Trust } from "./TrustsSection";

const trust = (over: Partial<Trust>): Trust => ({
  partner: "partner.test", direction: "both", kind: "forest", transitive: true, selectiveAuthentication: true,
  quarantined: false, treatAsExternal: false, createdAt: "2026-10-01T08:00:00Z", changedAt: null, ...over,
});

function controller(items: Trust[], refusal?: string) {
  return {
    ...baseRoutes(sessionView()),
    "POST /devices/:id/winmod-read/:action": (): FakeReply => ok({ action: "trust_list", takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: "r-list" }),
    "POST /devices/:id/winmod/:action": (): FakeReply => ok({ jobId: "j", runId: "r-verify", action: "trust_verify", status: "queued", expiresAt: "2026-11-26T11:00:00Z" }),
    "GET /winmod/runs/:id": (req): FakeReply => {
      const base = { runId: req.params.id, deviceId: "d1", version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z" };
      if (req.params.id === "r-list") return ok({ ...base, ok: true, data: { domain: "corp.test", items } });
      if (refusal) return ok({ ...base, ok: false, failure: { code: "not_found", message: refusal } });
      return ok({
        ...base, ok: true,
        data: {
          partner: "partner.test", partnerController: "dc2.partner.test",
          checks: [
            { name: "find_controller", state: "ok", detail: "Found." },
            { name: "secure_channel", state: "critical", detail: "Windows returned status 1311 ERROR_NO_LOGON_SERVERS." },
          ],
        },
      });
    },
  } as Parameters<typeof installFakeApi>[0];
}

describe("the Trusts section", () => {
  it("says so when the domain has no trusts", async () => {
    installFakeApi(controller([]));
    renderWithProviders(<TrustsSection deviceId="d1" />);
    expect(await screen.findByText("This domain has no trusts")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /verify/i })).toBeNull();
  });

  it("lists the trusts in plain words and shows what a check found", async () => {
    installFakeApi(controller([trust({}), trust({ partner: "old.example", direction: "disabled", kind: "external", transitive: false, quarantined: true, selectiveAuthentication: false })]));
    renderWithProviders(<TrustsSection deviceId="d1" />);
    const old = (await screen.findByText("old.example")).closest("tr")!;
    expect(within(old).getByText("Turned off")).toBeInTheDocument();
    expect(within(old).getByText("Not transitive")).toBeInTheDocument();
    expect(within(old).getByText(/Strict: only the partner domain/)).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Verify partner.test" }));
    expect(await screen.findByText("Failed")).toBeInTheDocument();
    expect(screen.getByText(/status 1311/)).toBeInTheDocument();
    expect(screen.getByText("Answered by dc2.partner.test")).toBeInTheDocument();
  });

  it("shows the controller's refusal", async () => {
    installFakeApi(controller([trust({})], "This domain has no trust with that name."));
    renderWithProviders(<TrustsSection deviceId="d1" />);
    await userEvent.click(await screen.findByRole("button", { name: "Verify partner.test" }));
    expect(await screen.findByText("This domain has no trust with that name.")).toBeInTheDocument();
  });
});
