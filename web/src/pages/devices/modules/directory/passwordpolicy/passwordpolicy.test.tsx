import { describe, expect, it } from "vitest";
import { render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { MemoryRouter } from "react-router";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { installFakeApi, ok, type FakeReply } from "../../../../../test/fakeApi";
import { PasswordPolicySection } from "./PasswordPolicySection";
import { fromDraft, NEW_POLICY, toDraft } from "./settings";
import { UserPolicyLine } from "./UserPolicyLine";
import type { Policies } from "./types";

// Password and lockout policies (ADR-0130): what is shown, what is sent and what asks for a typed word.

const ID = "7b0d8c2e-52b4-4a71-9d0a-4a3a8f1f7c11";
const SETTINGS = { ...NEW_POLICY, minLength: 7, lockoutThreshold: 0, maxAgeDays: 42 };
const POLICIES: Policies = {
  domain: "corp.test",
  default: SETTINGS,
  groupPolicy: { state: "sets", names: ["Default Domain Policy"] },
  items: [
    { ...NEW_POLICY, id: ID, name: "Staff rules", precedence: 10, appliesToTotal: 1, appliesTo: [{ id: "S-1-5-21-1-2-3-1300", name: "Sales", kind: "group", protection: "none", reason: "" }] },
    { ...NEW_POLICY, id: "8b0d8c2e-52b4-4a71-9d0a-4a3a8f1f7c11", name: "Admin rules", precedence: 1, appliesToTotal: 1, appliesTo: [{ id: "S-1-5-21-1-2-3-512", name: "Domain Admins", kind: "group", protection: "protected", reason: "it is, or is inside, a privileged group" }] },
  ],
  total: 2,
};

function fake() {
  const data: Record<string, unknown> = {
    lockout_policy_read: POLICIES,
    lockout_policy_user: { source: "fine_grained", id: ID, name: "Staff rules", precedence: 10, ...NEW_POLICY },
    lockout_policy_default_set: { domain: "corp.test", before: SETTINGS, after: { ...SETTINGS, minLength: 12 }, previous: "minLength=7", groupPolicy: POLICIES.groupPolicy },
    lockout_policy_delete: { id: ID, name: "Staff rules", previous: "" },
    lockout_policy_apply: { policy: "Staff rules", subject: "Temps" },
    group_list: {
      items: [
        { id: "S-1-5-21-1-2-3-1301", sam: "Temps", name: "Temps", scope: "global", category: "security", description: "", protection: "none", reason: "" },
        { id: "S-1-5-21-1-2-3-1302", sam: "Printers", name: "Printers", scope: "domain_local", category: "security", description: "", protection: "none", reason: "" },
      ],
      next: null, scanned: 2, domainSid: "S-1-5-21-1-2-3",
    },
  };
  return installFakeApi({
    "POST /devices/:id/winmod-read/:action": (req): FakeReply => {
      const action = req.params.action!.replace("active_directory.", "");
      return ok({ action, takenAt: null, stale: true, data: null, refreshing: true, offline: false, runId: `r-${action}` });
    },
    "POST /devices/:id/winmod/:action": (req): FakeReply => {
      const action = req.params.action!.replace("active_directory.", "");
      return ok({ jobId: "j", runId: `r-${action}`, action, status: "queued", expiresAt: "2026-11-26T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req): FakeReply => {
      const action = req.params.id!.replace("r-", "");
      return ok({ runId: req.params.id, deviceId: "d1", action, version: 1, status: "succeeded", finishedAt: "2026-11-26T10:00:00Z", ok: true, data: data[action] });
    },
  });
}

const show = (node: React.ReactNode) => render(<QueryClientProvider client={new QueryClient()}>{node}</QueryClientProvider>);
const sentTo = (api: ReturnType<typeof fake>, action: string) => api.callsTo("POST /devices/:id/winmod/:action").find((c) => c.params.action === `active_directory.${action}`)!;

describe("password policies", () => {
  it("shows the domain policy, warns of Group Policy, and lists policies with whom they apply to", async () => {
    fake();
    show(<PasswordPolicySection deviceId="d1" canManage />);
    await screen.findByText("Staff rules");
    expect(screen.getByText(/Default Domain Policy/)).toBeInTheDocument();
    expect(screen.getByText("Never locked out")).toBeInTheDocument();
    const admins = screen.getByText("Admin rules").closest("tr")!;
    expect(within(admins).getByText("Protected")).toBeInTheDocument();
    expect(within(admins).queryByRole("button", { name: "Delete" })).toBeNull();
    expect(within(admins).queryByRole("button", { name: /Stop applying/ })).toBeNull();
    expect(within(screen.getByText("Staff rules").closest("tr")!).getByRole("button", { name: "Stop applying to Sales" })).toBeInTheDocument();
  });

  it("offers no change to someone who may only look", async () => {
    fake();
    show(<PasswordPolicySection deviceId="d1" canManage={false} />);
    await screen.findByText("Staff rules");
    expect(screen.queryByRole("button")).toBeNull();
  });

  it("changes the domain policy only after showing the change and typing the domain's name", async () => {
    const api = fake();
    show(<PasswordPolicySection deviceId="d1" canManage />);
    await screen.findByText("Staff rules");
    await userEvent.click(within(screen.getByRole("region", { name: "Domain policy" })).getByRole("button", { name: "Edit" }));
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Change policy" });
    const length = within(dialog).getByLabelText("Shortest password (characters)");
    await userEvent.clear(length);
    await userEvent.type(length, "12");
    expect(within(dialog).getByRole("list", { name: "Changes" }).textContent).toBe("Shortest password (characters): 7 to 12");
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByLabelText(/Type corp.test to confirm/), "corp.test");
    await userEvent.click(go);
    await within(dialog).findByText(/The policy was changed/);
    expect(sentTo(api, "lockout_policy_default_set").body).toEqual({
      params: { domain: "corp.test", ...SETTINGS, minLength: 12 },
      confirm: "active_directory.lockout_policy_default_set:corp.test",
    });
  });

  it("asks for the policy's name before deleting it", async () => {
    const api = fake();
    show(<PasswordPolicySection deviceId="d1" canManage />);
    const row = (await screen.findByText("Staff rules")).closest("tr")!;
    await userEvent.click(within(row).getByRole("button", { name: "Delete" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText(/Type Staff rules to confirm/), "Staff rules");
    await userEvent.click(within(dialog).getByRole("button", { name: "Delete policy" }));
    await within(dialog).findByText(/The policy was deleted/);
    expect(sentTo(api, "lockout_policy_delete").body).toEqual({ params: { id: ID }, confirm: `active_directory.lockout_policy_delete:${ID}` });
  });

  it("applies a policy only to what can have one", async () => {
    const api = fake();
    show(<PasswordPolicySection deviceId="d1" canManage />);
    const row = (await screen.findByText("Staff rules")).closest("tr")!;
    await userEvent.click(within(row).getByRole("button", { name: "Add" }));
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByLabelText("Find by name"), "T{Enter}");
    await userEvent.click(await within(dialog).findByRole("radio", { name: /Temps/ }));
    expect(within(dialog).queryByRole("radio", { name: /Printers/ })).toBeNull();
    await userEvent.click(within(dialog).getByRole("button", { name: "Apply" }));
    await within(dialog).findByText(/now applies/);
    expect(sentTo(api, "lockout_policy_apply").body).toEqual({ params: { id: ID, member: "S-1-5-21-1-2-3-1301" }, confirm: `active_directory.lockout_policy_apply:${ID}` });
  });

  it("says which policy counts for a user", async () => {
    fake();
    show(
      <MemoryRouter initialEntries={["/devices/d1?tab=roles&section=users"]}>
        <UserPolicyLine deviceId="d1" userId="S-1-5-21-1-2-3-1104" onShow={() => undefined} />
      </MemoryRouter>,
    );
    await screen.findByText(/Staff rules \(at least 14 characters/);
    expect(screen.getByRole("link", { name: "Show policies" })).toHaveAttribute("href", "/devices/d1?tab=roles&section=password-policies");
  });

  it("refuses what the server would refuse", () => {
    const bad = (over: Partial<typeof NEW_POLICY>) => "problem" in fromDraft(toDraft({ ...NEW_POLICY, ...over }));
    expect(bad({})).toBe(false);
    expect(bad({ minLength: 256 })).toBe(true);
    expect(bad({ lockoutDurationMinutes: 10, lockoutObservationMinutes: 11 })).toBe(true);
    expect(bad({ lockoutDurationMinutes: 0 })).toBe(false);
    expect(bad({ maxAgeDays: 1, minAgeDays: 1 })).toBe(true);
  });
});
